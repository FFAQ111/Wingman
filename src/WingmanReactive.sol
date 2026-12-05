// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IUniswapV2Pair } from "./interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "./interfaces/IWingmanExecutor.sol";
import { PoolPrice } from "./libraries/PoolPrice.sol";

/// @title WingmanReactive
/// @notice The follower's contract on Reactive Lasna. It follows the leader in and out: it subscribes to Uniswap V2
///         Swaps that pay the leader on the trading chain and asks the network to call the follower's WingmanExecutor
///         with each one, and it learns the executor's positions from its events and asks it to sell a position when
///         the leader moves that token out. While a position is open it also watches its pool's price, and asks the
///         executor to sell when the price reaches the position's take-profit or stop-loss line. The executor checks
///         everything again on arrival. Fees (lREACT) come out of this contract's own balance.
contract WingmanReactive is AbstractReactive {
    /// @notice A held pool's reserves as last seen, in the pool's order as in Sync.
    struct Reserves {
        uint112 reserve0;
        uint112 reserve1;
    }

    /// @notice What this contract keeps for each held pool, from PositionOpened until PositionClosed.
    struct Tracked {
        address token; // the position's token; zero means the pool is not tracked
        uint32 takeProfitAt; // earliest time (block.timestamp here, on Lasna) a take profit may be requested again
        uint32 stopLossAt; // the same for a stop loss: each has its own cooldown
        uint32 leaderExitAt; // earliest time a leader exit still pending may be retried
        uint256 takeProfitPrice; // PositionOpened's lines, UQ112x112 as PoolPrice prices them
        uint256 stopLossPrice;
        Reserves leaderExit; // E, the leader exit's benchmark while one is pending (pool order); zero means none
        Reserves stopLossBench; // the stop loss's benchmark while the price is under its line (see _moveStopLossWindow)
        Reserves windowMax; // the highest price seen in the current window under the line
        uint32 windowEndsAt; // when that window ends; zero while the price is above the line
    }

    /// @notice Gas for each executor callback. Fees are charged on gas used, so the headroom costs nothing: a copy buy
    ///         measured about 225,000 gas, and this leaves over three times that even if the callback proxy's own
    ///         130,000 comes out of it.
    uint64 public constant CALLBACK_GAS_LIMIT = 1_000_000;
    /// @notice After a take profit or stop loss is requested, the same kind waits this long before it may be requested
    ///         again for that pool. A callback lands in about 2 s and a sale's PositionClosed is back in a few more,
    ///         ending the tracking; this only keeps one request from being repeated while it is on its way, or after
    ///         the executor refused it.
    uint256 public constant COOLDOWN = 20 seconds;

    /// @notice The deployer (the follower): the only account that sets the executor and withdraws lREACT.
    address public immutable OWNER;
    /// @notice Where the leader trades and the executor lives (Base Sepolia, 84532).
    uint256 public immutable TRADING_CHAIN_ID;
    /// @notice The wallet being followed.
    address public immutable LEADER;
    /// @notice WETH on the trading chain: the side of each pool its price is counted in.
    address public immutable WETH;
    /// @notice WingmanExecutor on the trading chain. Set once, after deployment: the executor needs this contract's
    ///         address first, and accepts callbacks from it alone.
    address public executor;
    /// @notice The pool of each token the executor holds, from its PositionOpened until its PositionClosed.
    mapping(address token => address pool) public poolOf;
    /// @notice The latest reserves of each held token's pool: PositionOpened's, then each Sync.
    mapping(address pool => Reserves) public reservesOf;
    /// @notice Each held pool's position and exit state.
    mapping(address pool => Tracked) public trackedOf;
    /// @notice Whether the leader's buys are copied: stopFollowing turns it off, resumeFollowing back on. Positions
    ///         already open are followed out either way.
    bool public following;

    event ExecutorSet(address executor);
    event FollowingSet(bool following);
    event Untracked(address indexed token, address indexed pool);

    error NotOwner();
    error ExecutorAlreadySet();
    error ZeroAddress();
    error NotFollowing();
    error AlreadyFollowing();
    error NotTracked();

    modifier onlyOwner() {
        _onlyOwner();
        _;
    }

    /// @notice Subscribes to every pool's Swap that pays the leader (the executor checks the pool against the factory)
    ///         and to every token's Transfer that the leader sends. Send lREACT with the deployment to fund the fees.
    /// @param tradingChainId Where the leader trades and the executor lives.
    /// @param leader The wallet to follow.
    /// @param weth WETH on the trading chain.
    constructor(uint256 tradingChainId, address leader, address weth) payable {
        require(leader != address(0), ZeroAddress());
        require(weth != address(0), ZeroAddress());
        OWNER = msg.sender;
        TRADING_CHAIN_ID = tradingChainId;
        LEADER = leader;
        WETH = weth;
        following = true;
        SYSTEM.subscribe(
            tradingChainId,
            address(0),
            uint256(IUniswapV2Pair.Swap.selector),
            REACTIVE_IGNORE,
            uint256(uint160(leader)),
            REACTIVE_IGNORE
        );
        SYSTEM.subscribe(
            tradingChainId,
            address(0),
            uint256(IERC20.Transfer.selector),
            uint256(uint160(leader)),
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    /// @notice Called by the system contract for each subscribed event, dispatched by topic0. Whatever does not call
    ///         for a callback returns without one, since a revert would be charged all the same. Designs:
    ///         docs/superpowers/specs/2026-12-04-reactive-swap-design.md (Swap) and
    ///         docs/superpowers/specs/2026-12-04-leader-exit-design.md (the rest).
    function react(LogRecord calldata log) external onlySystem {
        uint256 topic0 = log.topic0;
        if (topic0 == uint256(IUniswapV2Pair.Swap.selector)) _onSwap(log);
        else if (topic0 == uint256(IERC20.Transfer.selector)) _onTransfer(log);
        else if (topic0 == uint256(IUniswapV2Pair.Sync.selector)) _onSync(log);
        else if (topic0 == uint256(IWingmanExecutor.PositionOpened.selector)) _onPositionOpened(log);
        else if (topic0 == uint256(IWingmanExecutor.PositionClosed.selector)) _onPositionClosed(log);
    }

    /// @notice Points the callbacks at the follower's WingmanExecutor and follows its positions. Only once: a redeploy
    ///         replaces both contracts.
    function setExecutor(address executor_) external onlyOwner {
        require(executor == address(0), ExecutorAlreadySet());
        require(executor_ != address(0), ZeroAddress());
        executor = executor_;
        emit ExecutorSet(executor_);
        SYSTEM.subscribe(
            TRADING_CHAIN_ID,
            executor_,
            uint256(IWingmanExecutor.PositionOpened.selector),
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
        SYSTEM.subscribe(
            TRADING_CHAIN_ID,
            executor_,
            uint256(IWingmanExecutor.PositionClosed.selector),
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    /// @notice Stops copying the leader's buys: unsubscribes from the leader's Swaps with the constructor's criteria.
    ///         Positions already open still exit with the leader, at take profit or at stop loss.
    function stopFollowing() external onlyOwner {
        require(following, NotFollowing());
        following = false;
        emit FollowingSet(false);
        _leaderSwaps(false);
    }

    /// @notice Copies the leader's buys again: subscribes to the leader's Swaps with the constructor's criteria.
    function resumeFollowing() external onlyOwner {
        require(!following, AlreadyFollowing());
        following = true;
        emit FollowingSet(true);
        _leaderSwaps(true);
    }

    /// @notice Forgets the position in `token` and stops its pool's Sync subscription, as a PositionClosed would: for
    ///         one this contract missed (while it owed lREACT, say). If the position is in fact still open, it no
    ///         longer exits by itself; close it on the executor with closePosition or withdrawPosition.
    function untrack(address token) external onlyOwner {
        address pool = poolOf[token];
        require(pool != address(0), NotTracked());
        emit Untracked(token, pool);
        _untrack(token, pool);
    }

    /// @notice Sends leftover fee lREACT back to the owner, e.g. before redeploying: with nothing left to pay its
    ///         fees, this contract stops reacting. The owner is the only recipient.
    function withdraw(uint256 amount) external onlyOwner {
        _pay(payable(OWNER), amount);
    }

    /// @notice Pays what this contract owes the system contract. While it owes, the network pauses its
    ///         subscriptions; once the contract holds enough lREACT again, anyone may call this.
    function coverDebt() external {
        _coverDebt();
    }

    function _onlyOwner() private view {
        require(msg.sender == OWNER, NotOwner());
    }

    /// @dev A Swap that paid the leader and can be a buy goes to the executor's onLeaderSwap. While following is off,
    ///      a Swap the network still delivers before the unsubscription takes effect is not copied.
    function _onSwap(LogRecord calldata log) private {
        address executor_ = executor;
        if (executor_ == address(0) || !following) return;
        // Anyone can emit a log with Swap's topic0 and the leader as topic2, with any data; decoding it could revert.
        if (log.data.length != 4 * 32) return;
        (uint256 amount0In, uint256 amount1In, uint256 amount0Out, uint256 amount1Out) =
            abi.decode(log.data, (uint256, uint256, uint256, uint256));
        // A buy pays one token in and takes the other out. Only the executor knows which side is WETH, so a sell by
        // the leader has the same shape here and stops there.
        bool buysToken1 = amount0In > 0 && amount1Out > 0 && amount1In == 0 && amount0Out == 0;
        bool buysToken0 = amount1In > 0 && amount0Out > 0 && amount0In == 0 && amount1Out == 0;
        if (!buysToken1 && !buysToken0) return;

        IWingmanExecutor.LeaderSwap memory swap = IWingmanExecutor.LeaderSwap({
            eventId: keccak256(abi.encode(log)),
            txHash: bytes32(log.txHash),
            logIndex: log.logIndex,
            pool: log.contractAddress,
            // forge-lint: disable-next-line(unsafe-typecast) -- topic2 is the leader's address, the subscription's match
            leader: address(uint160(log.topic2)),
            amount0In: amount0In,
            amount1In: amount1In,
            amount0Out: amount0Out,
            amount1Out: amount1Out
        });
        // The network replaces address(0) with this contract's address, which the executor checks.
        _requestCallback(executor_, abi.encodeCall(IWingmanExecutor.onLeaderSwap, (address(0), swap)));
    }

    /// @dev The leader moved a held token out: ask the executor to sell the whole position. The benchmark is E, the
    ///      pool as estimated after the leader's own sale of that amount (PoolPrice.afterSale: without the fee, so
    ///      never above the real sale), so however deep the leader dumps, only what others do before the callback
    ///      lands counts against the floor. E is kept: if the sale is blocked, a later Sync back at E's price retries
    ///      it (see _onSync). This contract need not learn whether the sale went through: one that does is followed by
    ///      PositionClosed within seconds, well inside the cooldown, and that ends the tracking. Every leader transfer
    ///      is requested at once and replaces E. Only a Transfer that moves tokens counts: most ERC-20s let anyone call
    ///      transferFrom(leader, anyone, 0) without an allowance (address poisoning does), and an ERC-721 Transfer
    ///      (same topic0) carries no data.
    function _onTransfer(LogRecord calldata log) private {
        address token = log.contractAddress;
        address pool = poolOf[token];
        if (pool == address(0)) return;
        if (log.data.length != 32) return;
        uint256 amount = abi.decode(log.data, (uint256));
        if (amount == 0) return;

        Reserves memory reserves = reservesOf[pool];
        bool wethIs0 = PoolPrice.wethIsToken0(WETH, token);
        (uint112 wethReserve, uint112 tokenReserve) = PoolPrice.sides(reserves.reserve0, reserves.reserve1, wethIs0);
        (uint112 wethAfter, uint112 tokenAfter) = PoolPrice.afterSale(wethReserve, tokenReserve, amount);
        (uint112 reserve0, uint112 reserve1) = PoolPrice.inPoolOrder(wethAfter, tokenAfter, wethIs0);
        Tracked storage tracked = trackedOf[pool];
        tracked.leaderExit = Reserves(reserve0, reserve1);
        tracked.leaderExitAt = _cooledDownAt();
        _requestExit(log, token, reserve0, reserve1, IWingmanExecutor.ExitKind.LeaderExit);
    }

    /// @dev A held pool traded: record its reserves, move the stop loss's window, then ask for at most one exit, the
    ///      first of these whose cooldown has passed: a take profit if the price reached its line, with this Sync as
    ///      its benchmark; a stop loss if the price reached its line, with the window's benchmark (_moveStopLossWindow);
    ///      a pending leader exit if the price is back at E, with E again as its benchmark (an attacker who holds the
    ///      price down cannot drag it lower). One request at most, because two requests from one Sync would share an
    ///      eventId and the executor would take the second for a repeat.
    function _onSync(LogRecord calldata log) private {
        address pool = log.contractAddress;
        Tracked storage tracked = trackedOf[pool];
        address token = tracked.token;
        // Not tracked: a Sync can still arrive after PositionClosed, before the unsubscription takes effect.
        if (token == address(0)) return;
        (uint112 reserve0, uint112 reserve1) = abi.decode(log.data, (uint112, uint112));
        Reserves memory before = reservesOf[pool];
        reservesOf[pool] = Reserves(reserve0, reserve1);
        if (reserve0 == 0 || reserve1 == 0) return; // a real V2 pool never empties a side: nothing to price

        bool wethIs0 = PoolPrice.wethIsToken0(WETH, token);
        (uint256 wethReserve, uint256 tokenReserve) = PoolPrice.sides(reserve0, reserve1, wethIs0);
        uint256 price = PoolPrice.spot(wethReserve, tokenReserve);
        bool belowStopLoss = PoolPrice.atOrBelow(price, tracked.stopLossPrice);
        _moveStopLossWindow(tracked, belowStopLoss, before, Reserves(reserve0, reserve1), price, wethIs0);
        if (PoolPrice.atOrAbove(price, tracked.takeProfitPrice) && _cooledDown(tracked.takeProfitAt)) {
            tracked.takeProfitAt = _cooledDownAt();
            _requestExit(log, token, reserve0, reserve1, IWingmanExecutor.ExitKind.TakeProfit);
        } else if (belowStopLoss && _cooledDown(tracked.stopLossAt)) {
            tracked.stopLossAt = _cooledDownAt();
            Reserves memory bench = tracked.stopLossBench;
            _requestExit(log, token, bench.reserve0, bench.reserve1, IWingmanExecutor.ExitKind.StopLoss);
        } else if (tracked.leaderExit.reserve0 != 0 && _cooledDown(tracked.leaderExitAt)) {
            Reserves memory estimate = tracked.leaderExit;
            (uint256 wethEstimate, uint256 tokenEstimate) =
                PoolPrice.sides(estimate.reserve0, estimate.reserve1, wethIs0);
            if (PoolPrice.atOrAbove(price, PoolPrice.spot(wethEstimate, tokenEstimate))) {
                tracked.leaderExitAt = _cooledDownAt();
                _requestExit(log, token, estimate.reserve0, estimate.reserve1, IWingmanExecutor.ExitKind.LeaderExit);
            }
        }
    }

    /// @dev Moves the stop loss's benchmark on every Sync, whether or not a request follows. Above the line there is
    ///      no window. On crossing it, the benchmark is the price before the crossing and a window of COOLDOWN opens;
    ///      each time a window ends with the price still under the line, the benchmark becomes the highest price seen
    ///      in that window and the next one opens. So a stop loss sells into a low price only once that price has
    ///      stood under the line for a whole window: a dump that is bought back at once (even one timed to land just
    ///      before a cooldown ends) never becomes the floor, while a real crash does, a window later. The benchmark
    ///      and the highest price are meaningful only while a window is open.
    function _moveStopLossWindow(
        Tracked storage tracked,
        bool below,
        Reserves memory before,
        Reserves memory current,
        uint256 price,
        bool wethIs0
    ) private {
        if (!below) {
            if (tracked.windowEndsAt != 0) tracked.windowEndsAt = 0;
        } else if (tracked.windowEndsAt == 0) {
            tracked.stopLossBench = before;
            tracked.windowMax = current;
            tracked.windowEndsAt = _cooledDownAt();
        } else if (_cooledDown(tracked.windowEndsAt)) {
            tracked.stopLossBench = tracked.windowMax;
            tracked.windowMax = current;
            tracked.windowEndsAt = _cooledDownAt();
        } else {
            Reserves memory highest = tracked.windowMax;
            (uint112 wethHighest, uint112 tokenHighest) = PoolPrice.sides(highest.reserve0, highest.reserve1, wethIs0);
            if (price > PoolPrice.spot(wethHighest, tokenHighest)) tracked.windowMax = current;
        }
    }

    /// @dev The executor opened a position: track its pool from the reserves after the buy and follow its Syncs. The
    ///      buy's own Sync came in the same transaction, before this subscription could take effect.
    function _onPositionOpened(LogRecord calldata log) private {
        // forge-lint: disable-next-line(unsafe-typecast) -- topic1 is PositionOpened's indexed token address
        address token = address(uint160(log.topic1));
        // forge-lint: disable-next-line(unsafe-typecast) -- topic2 is PositionOpened's indexed pool address
        address pool = address(uint160(log.topic2));
        (,, uint112 reserve0, uint112 reserve1, uint256 takeProfitPrice, uint256 stopLossPrice) =
            abi.decode(log.data, (uint256, uint256, uint112, uint112, uint256, uint256));
        poolOf[token] = pool;
        reservesOf[pool] = Reserves(reserve0, reserve1);
        trackedOf[pool] = Tracked({
            token: token,
            takeProfitAt: 0,
            stopLossAt: 0,
            leaderExitAt: 0,
            takeProfitPrice: takeProfitPrice,
            stopLossPrice: stopLossPrice,
            leaderExit: Reserves(0, 0),
            stopLossBench: Reserves(0, 0),
            windowMax: Reserves(0, 0),
            windowEndsAt: 0
        });
        SYSTEM.subscribe(
            TRADING_CHAIN_ID,
            pool,
            uint256(IUniswapV2Pair.Sync.selector),
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    /// @dev The executor closed a position, by any path: stop tracking its pool, if it still is tracked.
    function _onPositionClosed(LogRecord calldata log) private {
        // forge-lint: disable-next-line(unsafe-typecast) -- topic1 is PositionClosed's indexed token address
        address token = address(uint160(log.topic1));
        // forge-lint: disable-next-line(unsafe-typecast) -- topic2 is PositionClosed's indexed pool address
        address pool = address(uint160(log.topic2));
        if (trackedOf[pool].token == address(0)) return;
        _untrack(token, pool);
    }

    /// @dev Forgets a held pool and stops its Sync subscription. The arguments match the subscription exactly, or the
    ///      unsubscription would match nothing.
    function _untrack(address token, address pool) private {
        delete poolOf[token];
        delete reservesOf[pool];
        delete trackedOf[pool];
        SYSTEM.unsubscribe(
            TRADING_CHAIN_ID,
            pool,
            uint256(IUniswapV2Pair.Sync.selector),
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    /// @dev Subscribes to the leader's Swaps on any pool, or unsubscribes, with the constructor's exact criteria: an
    ///      unsubscription with any other criteria would match nothing.
    function _leaderSwaps(bool subscribe) private {
        uint256 swap = uint256(IUniswapV2Pair.Swap.selector);
        uint256 recipient = uint256(uint160(LEADER));
        if (subscribe) {
            SYSTEM.subscribe(TRADING_CHAIN_ID, address(0), swap, REACTIVE_IGNORE, recipient, REACTIVE_IGNORE);
        } else {
            SYSTEM.unsubscribe(TRADING_CHAIN_ID, address(0), swap, REACTIVE_IGNORE, recipient, REACTIVE_IGNORE);
        }
    }

    /// @dev Asks the executor to sell the position in `token`, with these reserves (in the pool's order) as the
    ///      benchmark. A pool is tracked only after the executor's PositionOpened, so the executor is set.
    function _requestExit(
        LogRecord calldata log,
        address token,
        uint112 reserve0,
        uint112 reserve1,
        IWingmanExecutor.ExitKind kind
    ) private {
        IWingmanExecutor.Exit memory exit = IWingmanExecutor.Exit({
            eventId: keccak256(abi.encode(log)),
            txHash: bytes32(log.txHash),
            logIndex: log.logIndex,
            token: token,
            reserve0: reserve0,
            reserve1: reserve1,
            kind: kind
        });
        _requestCallback(executor, abi.encodeCall(IWingmanExecutor.onExit, (address(0), exit)));
    }

    /// @dev Whether a cooldown that ends at `at` has passed.
    function _cooledDown(uint32 at) private view returns (bool) {
        // forge-lint: disable-next-line(block-timestamp) -- cooldowns last tens of seconds; a validator's nudge is not
        return block.timestamp >= at;
    }

    /// @dev When a cooldown that starts now ends.
    function _cooledDownAt() private view returns (uint32) {
        // forge-lint: disable-next-line(unsafe-typecast) -- block.timestamp fits in uint32 until 2106
        return uint32(block.timestamp + COOLDOWN);
    }

    function _requestCallback(address executor_, bytes memory payload) private {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: TRADING_CHAIN_ID, recipient: executor_, gasLimit: CALLBACK_GAS_LIMIT, payload: payload
            })
        );
    }
}
