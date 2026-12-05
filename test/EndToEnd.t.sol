// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Vm } from "forge-std/Vm.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { CallbackResult, FeeMode, ReactiveTest } from "reactive-test-lib/ReactiveTest.sol";
import { OmniConstants } from "reactive-test-lib/OmniConstants.sol";
import { Config } from "../script/Config.sol";
import { DemoConfig } from "../script/DemoConfig.sol";
import { WingmanExecutor } from "../src/WingmanExecutor.sol";
import { WingmanReactive } from "../src/WingmanReactive.sol";
import { Launchpad } from "../src/demo/Launchpad.sol";
import { V2Factory } from "../src/demo/V2Factory.sol";
import { V2Router } from "../src/demo/V2Router.sol";
import { IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "../src/interfaces/IWingmanExecutor.sol";
import { WETH } from "./mocks/WETH.sol";

/// @notice The whole loop with the real contracts, on reactive-test-lib (omni branch), which runs the real Omni system
///         contract and callback proxy: the leader buys on the demo market on Base Sepolia, WingmanReactive on Lasna
///         sees the Swap and requests a callback, and the proxy delivers it to WingmanExecutor, which copies the buy.
///         Amounts and limits are the demo's (DemoConfig).
contract EndToEndTest is ReactiveTest {
    /// @dev One CallbackHandled event from the executor.
    struct Handled {
        bytes32 eventId;
        IWingmanExecutor.Status status;
    }

    address internal follower = makeAddr("follower");
    address internal leader = makeAddr("leader");
    address internal market = makeAddr("market");

    WETH internal weth;
    V2Factory internal factory;
    Launchpad internal launchpad;
    V2Router internal router;
    WingmanReactive internal reactive;
    WingmanExecutor internal executor;

    function setUp() public {
        _reactiveSetUp(Config.LASNA_CHAIN_ID);
        address callbackProxy = _registerChain(Config.BASE_SEPOLIA_CHAIN_ID);

        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        weth = new WETH();
        factory = new V2Factory();
        launchpad = new Launchpad(factory, weth);
        router = new V2Router(factory, weth);

        // The follower deploys in order: WingmanReactive, the executor that accepts its callbacks, then setExecutor.
        _switchToChain(Config.LASNA_CHAIN_ID);
        vm.prank(follower);
        reactive = new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, leader, address(weth));
        _registerContract(Config.LASNA_CHAIN_ID, address(reactive));

        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        vm.prank(follower);
        executor = new WingmanExecutor(
            IPayable(payable(callbackProxy)),
            address(reactive),
            weth,
            factory,
            launchpad,
            DemoConfig.FEE_BPS,
            WingmanExecutor.Limits({
                maxPerTrade: DemoConfig.MAX_PER_TRADE,
                dailyCap: DemoConfig.DAILY_CAP,
                minLeaderWeth: DemoConfig.MIN_LEADER_WETH,
                maxDriftBps: DemoConfig.MAX_DRIFT_BPS,
                maxPositions: DemoConfig.MAX_POSITIONS,
                exitSlippageBps: DemoConfig.EXIT_SLIPPAGE_BPS,
                takeProfitBps: DemoConfig.TAKE_PROFIT_BPS,
                stopLossBps: DemoConfig.STOP_LOSS_BPS
            })
        );
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, address(executor));
        // The follower's WETH stays in the follower's wallet; the allowance caps what the executor can spend.
        hoax(follower, DemoConfig.DAILY_CAP);
        weth.deposit{ value: DemoConfig.DAILY_CAP }();
        vm.prank(follower);
        weth.approve(address(executor), DemoConfig.DAILY_CAP);

        _switchToChain(Config.LASNA_CHAIN_ID);
        vm.prank(follower);
        reactive.setExecutor(address(executor));
    }

    function test_leaderBuy_isCopiedThroughTheLoop() public {
        (address token,) = _launch();
        _leaderBuys(token);
        uint256 followerWeth = weth.balanceOf(follower);

        CallbackResult[] memory r = _react(FeeMode.Subsidized);

        assertEq(r.length, 1, "one callback");
        assertEq(r[0].recipient, address(executor));
        assertTrue(r[0].success, "the executor accepted it");
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.Bought);
        assertEq(followerWeth - weth.balanceOf(follower), DemoConfig.MAX_PER_TRADE, "min(leader's WETH, maxPerTrade)");
        uint256 bought = IERC20(token).balanceOf(address(executor));
        assertGt(bought, 0, "the tokens go to the executor");
        (uint256 held,,) = executor.positionOf(token);
        assertEq(held, bought);
        assertEq(weth.balanceOf(address(executor)), 0, "no WETH stays in the executor");
    }

    // ---------------------------------------------------------------- eventId

    /// test-lib gives every LogRecord txHash 0 and logIndex 0, so two buys in one block differ only in their content.
    /// The eventId hashes the whole LogRecord, so the second buy is not taken for a repeat of the first.
    function test_twoBuysInOneBlock_haveDistinctEventIds() public {
        (address a,) = _launch();
        (address b,) = _launch();
        _leaderBuys(a);
        _leaderBuys(b);

        _react(FeeMode.Subsidized);

        Handled[] memory h = _handled();
        assertEq(h.length, 2, "both delivered");
        assertNotEq(h[0].eventId, h[1].eventId, "distinct eventIds");
        _assertStatus(h[0].status, IWingmanExecutor.Status.Bought);
        _assertStatus(h[1].status, IWingmanExecutor.Status.Bought);
        assertGt(IERC20(a).balanceOf(address(executor)), 0);
        assertGt(IERC20(b).balanceOf(address(executor)), 0);
    }

    /// The network may deliver the same LogRecord again. Here the leader's Swap goes back into the stream test-lib
    /// processes next; in the same block it becomes the identical LogRecord (another block would change blockNumber).
    /// WingmanReactive requests the callback again, and the executor skips it.
    function test_resentLogRecord_isHandledOnce() public {
        (address token, address pool) = _launch();
        _leaderBuys(token);
        _react(FeeMode.Subsidized);
        Handled[] memory first = _handled();
        _assertStatus(first[0].status, IWingmanExecutor.Status.Bought);
        (, Vm.Log memory leaderSwap) = _findEmitted(pool, IUniswapV2Pair.Swap.selector);
        assertEq(leaderSwap.topics[2], bytes32(uint256(uint160(leader))), "the leader's Swap, not our copy");
        uint256 followerWeth = weth.balanceOf(follower);
        (uint256 held,,) = executor.positionOf(token);

        _env.pendingLogs.push(leaderSwap); // delivered again
        CallbackResult[] memory r = _react(FeeMode.Subsidized);

        assertEq(r.length, 1, "requested again");
        Handled[] memory second = _handled();
        assertEq(second.length, 1);
        assertEq(second[0].eventId, first[0].eventId, "same LogRecord, same eventId");
        _assertStatus(second[0].status, IWingmanExecutor.Status.Duplicate);
        assertEq(weth.balanceOf(follower), followerWeth, "no second buy");
        (uint256 heldAfter,,) = executor.positionOf(token);
        assertEq(heldAfter, held);
    }

    // ---------------------------------------------------------------- exit

    function test_leaderExit_isFollowedThroughTheLoop() public {
        (address token, address pool) = _launch();
        _leaderBuys(token);
        _react(FeeMode.Subsidized); // the copy buy
        _react(FeeMode.Subsidized); // PositionOpened: WingmanReactive tracks the pool and subscribes to its Sync
        assertEq(reactive.poolOf(token), pool);
        uint256 followerWeth = weth.balanceOf(follower);
        _leaderSellsAll(token);

        CallbackResult[] memory r = _react(FeeMode.Subsidized); // the leader's Transfer: onExit
        assertEq(r.length, 1, "one callback");
        assertTrue(r[0].success, "the executor accepted it");
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.Exited);
        assertGt(weth.balanceOf(follower), followerWeth, "the sale pays the follower");
        assertEq(IERC20(token).balanceOf(address(executor)), 0, "the whole position is sold");

        _react(FeeMode.Subsidized); // PositionClosed
        assertEq(reactive.poolOf(token), address(0), "no longer tracked");
        (uint112 reserve0, uint112 reserve1) = reactive.reservesOf(pool);
        assertEq(reserve0, 0);
        assertEq(reserve1, 0);
    }

    /// The pool's trades after the copy reach WingmanReactive as Syncs, and the latest is the exit's benchmark.
    function test_tradeAfterTheCopy_becomesTheExitBenchmark() public {
        (address token, address pool) = _launch();
        _leaderBuys(token);
        _react(FeeMode.Subsidized); // the copy buy
        _react(FeeMode.Subsidized); // PositionOpened
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        hoax(market, DemoConfig.LEADER_BUY);
        router.buy{ value: DemoConfig.LEADER_BUY }(token, 0);
        (uint112 reserve0, uint112 reserve1,) = IUniswapV2Pair(pool).getReserves();
        _switchToChain(Config.LASNA_CHAIN_ID);

        _react(FeeMode.Subsidized); // the market's Sync
        (uint112 recorded0, uint112 recorded1) = reactive.reservesOf(pool);
        assertEq(recorded0, reserve0, "the market's trade is the benchmark now");
        assertEq(recorded1, reserve1);

        _leaderSellsAll(token);
        _react(FeeMode.Subsidized);
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.Exited);
    }

    /// Once the owner closes the position by hand, WingmanReactive no longer follows the leader out of that token.
    function test_manualClose_stopsFollowingTheExit() public {
        (address token, address pool) = _launch();
        _leaderBuys(token);
        _react(FeeMode.Subsidized); // the copy buy
        _react(FeeMode.Subsidized); // PositionOpened
        assertEq(reactive.poolOf(token), pool);
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        vm.prank(follower);
        executor.closePosition(token, 0);
        _switchToChain(Config.LASNA_CHAIN_ID);

        _react(FeeMode.Subsidized); // PositionClosed
        assertEq(reactive.poolOf(token), address(0), "no longer tracked");
        _leaderSellsAll(token);
        _react(FeeMode.Subsidized);
        assertEq(_countEmitted(Config.SYSTEM_CONTRACT, OmniConstants.TOPIC_CALLBACK_REQUEST), 0, "no exit asked");
    }

    /// The same when the owner takes the tokens back unsold.
    function test_withdrawnPosition_stopsFollowingTheExit() public {
        (address token, address pool) = _launch();
        _leaderBuys(token);
        _react(FeeMode.Subsidized); // the copy buy
        _react(FeeMode.Subsidized); // PositionOpened
        assertEq(reactive.poolOf(token), pool);
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        vm.prank(follower);
        executor.withdrawPosition(token);
        _switchToChain(Config.LASNA_CHAIN_ID);

        _react(FeeMode.Subsidized); // PositionClosed
        assertEq(reactive.poolOf(token), address(0), "no longer tracked");
        _leaderSellsAll(token);
        _react(FeeMode.Subsidized);
        assertEq(_countEmitted(Config.SYSTEM_CONTRACT, OmniConstants.TOPIC_CALLBACK_REQUEST), 0, "no exit asked");
    }

    /// Anyone can call the demo MemeToken's transferFrom(leader, anyone, 0) without an allowance (allowance -= 0 does
    /// not underflow): it emits a Transfer from the leader that moves nothing, which must not sell the position.
    function test_zeroTransferFromByAnyone_doesNotExit() public {
        (address token, address pool) = _launch();
        _leaderBuys(token);
        _react(FeeMode.Subsidized); // the copy buy
        _react(FeeMode.Subsidized); // PositionOpened
        address poisoner = makeAddr("poisoner");
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        vm.prank(poisoner);
        assertTrue(IERC20(token).transferFrom(leader, poisoner, 0));
        _switchToChain(Config.LASNA_CHAIN_ID);

        _react(FeeMode.Subsidized);
        assertEq(_countEmitted(Config.SYSTEM_CONTRACT, OmniConstants.TOPIC_CALLBACK_REQUEST), 0, "no exit asked");
        (uint256 held,,) = executor.positionOf(token);
        assertGt(held, 0, "the position stays");
        assertEq(reactive.poolOf(token), pool);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev The market launches a token with the demo pool depth. test-lib drops the events of contracts it does not
    ///      know, so the new pool is registered.
    function _launch() internal returns (address token, address pool) {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        hoax(market, DemoConfig.POOL_ETH);
        (token, pool) = launchpad.launch{ value: DemoConfig.POOL_ETH }("Meme", "MEME");
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, pool);
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, token); // its Transfers carry the leader's exits
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    /// @dev The leader buys `token` at the demo size, with native ETH through the router.
    function _leaderBuys(address token) internal {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        hoax(leader, DemoConfig.LEADER_BUY);
        router.buy{ value: DemoConfig.LEADER_BUY }(token, 0);
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    /// @dev The leader sells every token it holds through the router: its Transfer into the pair is the exit signal.
    function _leaderSellsAll(address token) internal {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        vm.startPrank(leader);
        IERC20(token).approve(address(router), type(uint256).max);
        router.sell(token, 0);
        vm.stopPrank();
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    /// @dev The executor's CallbackHandled events from the last _react, in delivery order.
    function _handled() internal view returns (Handled[] memory out) {
        out = new Handled[](_countEmitted(address(executor), IWingmanExecutor.CallbackHandled.selector));
        Vm.Log[] memory logs = _recordedLogs();
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory log = logs[i];
            if (log.emitter != address(executor) || log.topics[0] != IWingmanExecutor.CallbackHandled.selector) {
                continue;
            }
            (, IWingmanExecutor.Status status) = abi.decode(log.data, (uint256, IWingmanExecutor.Status));
            out[n++] = Handled(log.topics[1], status);
        }
    }

    function _assertStatus(IWingmanExecutor.Status actual, IWingmanExecutor.Status expected) internal pure {
        assertEq(uint256(actual), uint256(expected), "status");
    }
}
