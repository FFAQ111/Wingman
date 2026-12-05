// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ILaunchpad } from "./interfaces/ILaunchpad.sol";
import { IUniswapV2Factory, IUniswapV2Pair } from "./interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "./interfaces/IWingmanExecutor.sol";
import { PoolPrice } from "./libraries/PoolPrice.sol";

/// @title WingmanExecutor
/// @notice The follower's own contract on Base Sepolia. When WingmanReactive reports a Swap that paid the leader, it
///         checks the trade again on arrival and, if every check passes, copies the buy straight against the pool:
///         WETH goes from the owner's wallet into the pool and the tokens come here. When WingmanReactive asks to
///         sell a position (the leader moved the token out, or the price reached the take-profit or stop-loss line),
///         it checks the request against the pool's price now and sells the whole position the same way: the tokens
///         go into the pool and the pool pays the WETH straight to the owner. It never holds WETH, and it can only
///         pay the owner or the callback proxy.
contract WingmanExecutor is IWingmanExecutor, AbstractCallback {
    /// @notice The follower's limits, set by the owner.
    struct Limits {
        uint256 maxPerTrade; // WETH per copy buy: min(the leader's WETH, this)
        uint256 dailyCap; // WETH per UTC day
        uint256 minLeaderWeth; // leader buys below this are ignored
        uint256 maxDriftBps; // our average price may be at most this much above the leader's
        uint256 maxPositions;
        uint256 exitSlippageBps; // floor of a leader exit or stop loss: at most this much below its benchmark;
        // 10,000 sells at any price
        uint256 takeProfitBps; // take-profit price: this much above the position's average price
        uint256 stopLossBps; // stop-loss price: this much below the position's average price
    }

    /// @notice An open position. Its prices are set when it opens, as in PositionOpened.
    struct Position {
        uint256 tokens; // held; zero means no position
        uint256 takeProfitPrice;
        uint256 stopLossPrice;
    }

    /// @notice Highest takeProfitBps: a take-profit price of 101 times the average price. Within it, pricing a
    ///         position cannot overflow.
    uint256 public constant MAX_TAKE_PROFIT_BPS = 1_000_000;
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
    mapping(address token => Position) public positionOf;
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
    /// @notice exitSlippageBps above 10,000 is meaningless: 10,000 already sells at any price.
    error ExitSlippageTooHigh();
    /// @notice stopLossBps above 10,000 would put the stop-loss price below zero.
    error StopLossTooHigh();
    /// @notice takeProfitBps must be above zero (a take-profit at the average price fires at once) and at most
    ///         MAX_TAKE_PROFIT_BPS.
    error TakeProfitOutOfRange();
    /// @notice closePosition found no position in that token.
    error NothingToClose();
    /// @notice closePosition: selling now would bring no WETH, or less than the owner's minimum.
    error BelowMinWethOut();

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

    /// @inheritdoc IWingmanExecutor
    /// @dev A take profit sells only if the pool's price is still at its line, with no floor; a stop loss only if the
    ///      price is still at or under its line, and not below the floor; a leader exit if it clears the floor.
    function onExit(address callbackSender, Exit calldata exit)
        external
        onlyServiceProvider
        onlyCallbackSender(callbackSender)
    {
        // Nothing can reenter between _exit's calls and this event: only the callback proxy may call this function,
        // and a position exists only in a token and pool checked against the launchpad and the factory.
        // forge-lint: disable-next-line(reentrancy-events)
        emit CallbackHandled(exit.eventId, exit.txHash, exit.logIndex, _exit(exit));
    }

    function setLimits(Limits calldata limits_) external onlyOwner {
        _setLimits(limits_);
    }

    /// @notice Sells the whole position in `token` at the pool's price: the way out when an automatic exit was
    ///         refused, since a callback is never retried. The pool pays the WETH straight to the owner.
    /// @param minWethOut The least WETH the owner accepts; below it, or if the sale brings nothing, this reverts.
    function closePosition(address token, uint256 minWethOut) external onlyOwner {
        uint256 tokens = positionOf[token].tokens;
        require(tokens > 0, NothingToClose());
        (address pool, bool wethIs0, uint256 wethOut,) = _quoteSale(token, tokens);
        require(wethOut > 0 && wethOut >= minWethOut, BelowMinWethOut());
        _sell(token, pool, wethIs0, tokens, wethOut);
    }

    /// @notice Sends the whole position in `token` to the owner unsold: the way out when no sale can close it, e.g.
    ///         when its pool has no WETH left to pay. It closes like a sale, so WingmanReactive stops tracking it.
    // forge-lint: disable-next-line(missing-zero-check) -- address(0) never holds a position: NothingToClose
    function withdrawPosition(address token) external onlyOwner {
        uint256 tokens = positionOf[token].tokens;
        require(tokens > 0, NothingToClose());
        _close(token, FACTORY.getPair(token, address(WETH)), tokens, 0);
        require(IERC20(token).transfer(OWNER, tokens), TransferFailed());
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
        require(limits_.exitSlippageBps <= BPS, ExitSlippageTooHigh());
        require(limits_.stopLossBps <= BPS, StopLossTooHigh());
        require(limits_.takeProfitBps > 0 && limits_.takeProfitBps <= MAX_TAKE_PROFIT_BPS, TakeProfitOutOfRange());
        limits = limits_;
        emit LimitsSet(limits_);
    }

    /// @dev Uniswap V2's getAmountOut with this factory's fee: the most `reserveOut` that `amountIn` buys.
    function _amountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) private view returns (uint256) {
        uint256 amountInWithFee = amountIn * (BPS - FEE_BPS);
        return amountInWithFee * reserveOut / (reserveIn * BPS + amountInWithFee);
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

        if (positionOf[token].tokens != 0) return Status.Holding;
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
        uint256 out = _amountOut(amount, wethReserve, tokenReserve);
        // Pay at most maxDriftBps above the leader's average price. The benchmark comes from the leader's own fill,
        // not the pool's current reserves, so a pump after the leader's buy cannot make us overpay. A pump before
        // the leader's buy raises the benchmark itself, which no check here can see (a known limitation).
        uint256 minOut = amount * tokenOut * BPS / (wethIn * (BPS + limits_.maxDriftBps));
        if (out == 0 || out < minOut) return Status.PriceDrift; // nothing to buy at an acceptable price

        // The exit prices are our average price (amount / out, as UQ112x112) moved by the limits, set for good:
        // changing the limits later moves no open position. One division each, at the end, so nothing is rounded twice.
        uint256 takeProfitPrice = amount * PoolPrice.Q112 * (BPS + limits_.takeProfitBps) / (out * BPS);
        uint256 stopLossPrice = amount * PoolPrice.Q112 * (BPS - limits_.stopLossBps) / (out * BPS);
        spentToday = spent + amount;
        spentDay = today;
        positionOf[token] = Position(out, takeProfitPrice, stopLossPrice);
        ++openPositions;

        require(WETH.transferFrom(OWNER, pool, amount), TransferFailed());
        (uint256 amount0Out, uint256 amount1Out) = wethIs0 ? (uint256(0), out) : (out, uint256(0));
        IUniswapV2Pair(pool).swap(amount0Out, amount1Out, address(this), "");
        // Read back rather than worked out from the reserves before: a pool can hold more than its reserves, and
        // swap() counts that surplus in. These are WingmanReactive's first exit benchmark.
        // forge-lint: disable-next-line(unused-return) -- blockTimestampLast is not needed
        (uint112 reserveAfter0, uint112 reserveAfter1,) = IUniswapV2Pair(pool).getReserves();
        // Nothing can reenter between the calls above and this event: the pool and token were checked against the
        // factory and the launchpad before any transfer.
        // forge-lint: disable-next-line(reentrancy-events)
        emit PositionOpened(token, pool, amount, out, reserveAfter0, reserveAfter1, takeProfitPrice, stopLossPrice);
        return Status.Bought;
    }

    /// @dev Runs the checks in the order of the design (docs/superpowers/specs/2026-12-05-take-profit-stop-loss-design.md,
    ///      "executor：onExit"); the first one that fails names the status. Nothing moves before every check has passed.
    function _exit(Exit calldata exit) private returns (Status) {
        if (handled[exit.eventId]) return Status.Duplicate;
        handled[exit.eventId] = true; // before any external call, so a skipped exit is never retried

        Position memory position = positionOf[exit.token];
        if (position.tokens == 0) return Status.NoPosition;
        (address pool, bool wethIs0, uint256 wethOut, uint256 price) = _quoteSale(exit.token, position.tokens);
        if (exit.kind == ExitKind.TakeProfit) {
            // Still at the line means the sale brings at least the take-profit price (less our own price impact):
            // no floor is needed, and a pump that already faded is not sold into.
            if (!PoolPrice.atOrAbove(price, position.takeProfitPrice)) return Status.TriggerNotMet;
        } else {
            if (exit.kind == ExitKind.StopLoss && !PoolPrice.atOrBelow(price, position.stopLossPrice)) {
                return Status.TriggerNotMet;
            }
            // The floor comes from WingmanReactive's benchmark, not from the pool's current reserves, so a dump just
            // before this callback cannot make us sell cheap. WingmanReactive never sends an empty side; one is
            // refused rather than read as no floor. A benchmark that rounds to zero (a pessimistic leader-exit
            // estimate) is no floor, the same as exitSlippageBps at 100%.
            if (exit.reserve0 == 0 || exit.reserve1 == 0) return Status.ExitSlippage;
            (uint256 wethBench, uint256 tokenBench) = PoolPrice.sides(exit.reserve0, exit.reserve1, wethIs0);
            uint256 minOut = _amountOut(position.tokens, tokenBench, wethBench) * (BPS - limits.exitSlippageBps) / BPS;
            if (wethOut < minOut) return Status.ExitSlippage;
        }
        if (wethOut == 0) return Status.ExitSlippage; // a sale that brings nothing is not made

        _sell(exit.token, pool, wethIs0, position.tokens, wethOut);
        return Status.Exited;
    }

    /// @dev The pool a position trades in, which side WETH is on, the WETH that selling `tokens` brings at the pool's
    ///      current reserves, and the pool's price (PoolPrice.spot, as WingmanReactive computes it). A position's pool
    ///      is the factory's pair, which the copy buy checked.
    function _quoteSale(address token, uint256 tokens)
        private
        view
        returns (address pool, bool wethIs0, uint256 wethOut, uint256 price)
    {
        pool = FACTORY.getPair(token, address(WETH));
        wethIs0 = PoolPrice.wethIsToken0(address(WETH), token);
        // forge-lint: disable-next-line(unused-return) -- blockTimestampLast is not needed
        (uint256 reserve0, uint256 reserve1,) = IUniswapV2Pair(pool).getReserves();
        (uint256 wethReserve, uint256 tokenReserve) = PoolPrice.sides(reserve0, reserve1, wethIs0);
        wethOut = _amountOut(tokens, tokenReserve, wethReserve);
        price = PoolPrice.spot(wethReserve, tokenReserve);
    }

    /// @dev Sells a whole position into its pool, which pays the WETH straight to the owner.
    function _sell(address token, address pool, bool wethIs0, uint256 tokens, uint256 wethOut) private {
        _close(token, pool, tokens, wethOut);
        require(IERC20(token).transfer(pool, tokens), TransferFailed());
        (uint256 amount0Out, uint256 amount1Out) = wethIs0 ? (wethOut, uint256(0)) : (uint256(0), wethOut);
        IUniswapV2Pair(pool).swap(amount0Out, amount1Out, OWNER, "");
    }

    /// @dev Every way out of a position starts here, before any transfer: the position is gone, and PositionClosed
    ///      tells WingmanReactive to stop tracking its pool.
    function _close(address token, address pool, uint256 tokens, uint256 wethOut) private {
        delete positionOf[token];
        --openPositions;
        emit PositionClosed(token, pool, tokens, wethOut);
    }
}
