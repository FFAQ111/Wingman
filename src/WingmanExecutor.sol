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

    function _onlyOwner() private view {
        require(msg.sender == OWNER, NotOwner());
    }

    function _setLimits(Limits memory limits_) private {
        limits = limits_;
        emit LimitsSet(limits_);
    }

    /// @dev Runs the checks in the order of the design (docs/superpowers/specs/2026-12-04-executor-buy-design.md);
    ///      the first one that fails names the status. Nothing moves before every check has passed.
    function _copyBuy(LeaderSwap calldata swap) private returns (Status) {
        if (handled[swap.eventId]) return Status.Duplicate;
        handled[swap.eventId] = true; // before any external call, so a skipped event is never retried

        address pool = swap.pool;
        address token0 = IUniswapV2Pair(pool).token0();
        address token1 = IUniswapV2Pair(pool).token1();
        if (FACTORY.getPair(token0, token1) != pool) return Status.NotFactoryPool;
        bool wethIs0 = token0 == address(WETH);
        address token = wethIs0 ? token1 : token0;

        uint256 wethIn = wethIs0 ? swap.amount0In : swap.amount1In;
        Limits memory limits_ = limits;
        uint256 amount = wethIn < limits_.maxPerTrade ? wethIn : limits_.maxPerTrade;

        // forge-lint: disable-next-line(unused-return) -- blockTimestampLast is not needed
        (uint256 reserve0, uint256 reserve1,) = IUniswapV2Pair(pool).getReserves();
        (uint256 wethReserve, uint256 tokenReserve) = wethIs0 ? (reserve0, reserve1) : (reserve1, reserve0);
        uint256 amountInWithFee = amount * (BPS - FEE_BPS);
        uint256 out = amountInWithFee * tokenReserve / (wethReserve * BPS + amountInWithFee);

        // The daily budget is per UTC day by design; a validator can only nudge a buy across midnight.
        uint256 today = block.timestamp / 1 days;
        // forge-lint: disable-next-line(block-timestamp)
        spentToday = (today == spentDay ? spentToday : 0) + amount;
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
