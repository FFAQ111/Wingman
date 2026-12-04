// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ILaunchpad } from "./interfaces/ILaunchpad.sol";
import { IUniswapV2Factory, IUniswapV2Pair } from "./interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "./interfaces/IWingmanExecutor.sol";

/// @title WingmanExecutor
/// @notice The follower's own contract on Base Sepolia. When WingmanReactive reports a Swap that paid the leader, it
///         checks the trade again on arrival and, if every check passes, copies the buy straight against the pool:
///         WETH goes from the owner's wallet into the pool and the tokens come here. It never holds WETH, and it can
///         only pay the owner or the callback proxy.
contract WingmanExecutor is IWingmanExecutor, AbstractCallback {
    /// @notice The follower's limits, set by the owner.
    struct Limits {
        uint256 maxPerTrade; // WETH per copy buy: min(the leader's WETH, this)
        uint256 dailyCap; // WETH per UTC day
        uint256 minLeaderWeth; // leader buys below this are ignored
        uint256 maxDriftBps; // our average price may be at most this much above the leader's
        uint256 maxPositions;
    }

    uint256 private constant BPS = 10_000;
    /// @dev Gas for each read of a pool's token0/token1. A real Uniswap V2 pair needs about 2,500 (one cold storage
    ///      read). The cap keeps a fake pool from burning the callback's gas limit, oversized return data included.
    uint256 private constant POOL_CALL_GAS = 20_000;

    address public immutable OWNER;
    IERC20 public immutable WETH;
    IUniswapV2Factory public immutable FACTORY;
    ILaunchpad public immutable LAUNCHPAD;
    /// @notice Swap fee of the factory's pools in basis points: 30 for Uniswap V2, 25 for PancakeSwap V2.
    uint256 public immutable FEE_BPS;

    Limits public limits;
    mapping(bytes32 eventId => bool) public handled;
    /// @notice Tokens held for each open position; zero means no position.
    mapping(address token => uint256 amount) public positionOf;
    uint256 public openPositions;
    /// @notice The UTC day (block.timestamp / 1 days) that spentToday counts.
    uint256 public spentDay;
    uint256 public spentToday;

    event LimitsSet(Limits limits);

    error NotOwner();
    /// @notice maxDriftBps above 10,000 (paying more than twice the leader's price) is refused.
    error MaxDriftTooHigh();
    /// @notice A zero maxPerTrade would size every copy buy at zero.
    error ZeroMaxPerTrade();

    modifier onlyOwner() {
        _onlyOwner();
        _;
    }

    /// @param callbackProxy Reactive's callback proxy on this chain; the only caller of the callback.
    /// @param reactive WingmanReactive, the only callback sender accepted.
    constructor(
        IPayable callbackProxy,
        address reactive,
        IERC20 weth,
        IUniswapV2Factory factory,
        ILaunchpad launchpad,
        uint256 feeBps,
        Limits memory limits_
    ) AbstractCallback(callbackProxy, reactive) {
        OWNER = msg.sender;
        WETH = weth;
        FACTORY = factory;
        LAUNCHPAD = launchpad;
        FEE_BPS = feeBps;
        _setLimits(limits_);
    }

    /// @inheritdoc IWingmanExecutor
    function onLeaderSwap(address callbackSender, LeaderSwap calldata swap)
        external
        onlyServiceProvider
        onlyCallbackSender(callbackSender)
    {
        // Nothing can reenter between _copyBuy's calls and this event: only the callback proxy may call this
        // function, and the pool and token are checked against the factory and the launchpad before any transfer.
        // forge-lint: disable-next-line(reentrancy-events)
        emit CallbackHandled(swap.eventId, swap.txHash, swap.logIndex, _copyBuy(swap));
    }

    function setLimits(Limits calldata limits_) external onlyOwner {
        _setLimits(limits_);
    }

    /// @notice Sends leftover fee ETH back to the owner, e.g. before redeploying. The owner is the only recipient.
    function withdrawEth(uint256 amount) external onlyOwner {
        _pay(payable(OWNER), amount);
    }

    /// @notice Pays what this contract owes the callback proxy. While it owes, the proxy refuses to deliver
    ///         callbacks; once the contract holds enough ETH again, anyone may call this.
    function coverDebt() external {
        _coverDebt();
    }

    function _onlyOwner() private view {
        require(msg.sender == OWNER, NotOwner());
    }

    /// @dev Reads token0 or token1 without trusting the pool: anyone can emit a Swap. The call gets a fixed gas
    ///      budget and at most 32 bytes of its return data are copied, so a fake pool can burn neither the gas
    ///      limit nor memory. Anything other than one clean address word (a revert, no data, a dirty word) reads
    ///      as address(0), which no factory pairs, so the pool check fails instead of the callback reverting.
    ///      A try/catch would not do: it cannot catch a failure to decode the return data.
    function _poolToken(address pool, bytes4 selector) private view returns (address) {
        bool ok;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            mstore(0, selector) // calldata is the 4-byte selector, built in scratch space
            ok := staticcall(POOL_CALL_GAS, pool, 0, 4, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        if (!ok || size != 32 || word > type(uint160).max) return address(0);
        // forge-lint: disable-next-line(unsafe-typecast) -- word fits in 160 bits, checked above
        return address(uint160(word));
    }

    function _setLimits(Limits memory limits_) private {
        require(limits_.maxDriftBps <= BPS, MaxDriftTooHigh());
        require(limits_.maxPerTrade > 0, ZeroMaxPerTrade());
        limits = limits_;
        emit LimitsSet(limits_);
    }

    /// @dev Runs the checks in the order of the design (docs/superpowers/specs/2026-12-04-executor-buy-design.md);
    ///      the first one that fails names the status. Nothing moves before every check has passed.
    function _copyBuy(LeaderSwap calldata swap) private returns (Status) {
        if (handled[swap.eventId]) return Status.Duplicate;
        handled[swap.eventId] = true; // before any external call, so a skipped event is never retried

        address pool = swap.pool;
        address token0 = _poolToken(pool, IUniswapV2Pair.token0.selector);
        address token1 = _poolToken(pool, IUniswapV2Pair.token1.selector);
        if (FACTORY.getPair(token0, token1) != pool) return Status.NotFactoryPool;
        bool wethIs0 = token0 == address(WETH);
        if (!wethIs0 && token1 != address(WETH)) return Status.NotWethPool;
        address token = wethIs0 ? token1 : token0;
        if (!LAUNCHPAD.isLaunched(token)) return Status.NotLaunched;

        (uint256 wethIn, uint256 tokenIn, uint256 wethOut, uint256 tokenOut) = wethIs0
            ? (swap.amount0In, swap.amount1In, swap.amount0Out, swap.amount1Out)
            : (swap.amount1In, swap.amount0In, swap.amount1Out, swap.amount0Out);
        if (wethIn == 0 || tokenOut == 0 || tokenIn != 0 || wethOut != 0) return Status.NotBuy;
        Limits memory limits_ = limits;
        if (wethIn < limits_.minLeaderWeth) return Status.LeaderTooSmall;
        // At least what this buy gave the leader, so a dust transfer to a leader who sold does not count.
        if (IERC20(token).balanceOf(swap.leader) < tokenOut) return Status.LeaderSold;

        if (positionOf[token] != 0) return Status.Holding;
        if (openPositions >= limits_.maxPositions) return Status.MaxPositions;
        uint256 amount = wethIn < limits_.maxPerTrade ? wethIn : limits_.maxPerTrade;
        // The daily budget is per UTC day by design; a validator can only nudge a buy across midnight.
        uint256 today = block.timestamp / 1 days;
        // forge-lint: disable-next-line(block-timestamp)
        uint256 spent = today == spentDay ? spentToday : 0;
        if (spent + amount > limits_.dailyCap) return Status.DailyCap;
        // Checked here so that transferFrom below cannot fail: a skipped buy returns, it never reverts.
        if (WETH.allowance(OWNER, address(this)) < amount || WETH.balanceOf(OWNER) < amount) return Status.NoFunds;

        // forge-lint: disable-next-line(unused-return) -- blockTimestampLast is not needed
        (uint256 reserve0, uint256 reserve1,) = IUniswapV2Pair(pool).getReserves();
        (uint256 wethReserve, uint256 tokenReserve) = wethIs0 ? (reserve0, reserve1) : (reserve1, reserve0);
        uint256 amountInWithFee = amount * (BPS - FEE_BPS);
        uint256 out = amountInWithFee * tokenReserve / (wethReserve * BPS + amountInWithFee);
        // Pay at most maxDriftBps above the leader's average price. The benchmark comes from the leader's own fill,
        // not the pool's current reserves, so a pump after the leader's buy cannot make us overpay. A pump before
        // the leader's buy raises the benchmark itself, which no check here can see (a known limitation).
        uint256 minOut = amount * tokenOut * BPS / (wethIn * (BPS + limits_.maxDriftBps));
        if (out == 0 || out < minOut) return Status.PriceDrift; // nothing to buy at an acceptable price

        spentToday = spent + amount;
        spentDay = today;
        positionOf[token] = out;
        ++openPositions;
        emit PositionOpened(token, pool, amount, out);

        require(WETH.transferFrom(OWNER, pool, amount), TransferFailed());
        (uint256 amount0Out, uint256 amount1Out) = wethIs0 ? (uint256(0), out) : (out, uint256(0));
        IUniswapV2Pair(pool).swap(amount0Out, amount1Out, address(this), "");
        return Status.Bought;
    }
}
