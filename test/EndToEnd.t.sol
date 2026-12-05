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

    /// @dev What the holder buys before the leader, to dump later: a full dump takes the price to about 0.44 of our
    ///      average (under the -30% stop loss, and 56% under the price before it); a tenth of it at a time crosses the
    ///      line about 8% under the step before.
    uint256 internal constant HOLDER_BUY = 0.0005 ether;

    address internal follower = makeAddr("follower");
    address internal leader = makeAddr("leader");
    address internal market = makeAddr("market");
    address internal holder = makeAddr("holder");
    uint256 internal sellers;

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

    // ---------------------------------------------------------------- take profit and stop loss

    /// The video's flow: the leader buys, we copy, the market lifts the price past the take-profit line, and the
    /// position sells by itself with a profit.
    function test_takeProfit_isTakenAfterThePriceRises() public {
        (address token,) = _launch();
        uint256 followerWeth = weth.balanceOf(follower);
        _copied(token);
        _trade(market, token, DemoConfig.PUMP_ETH);

        _react(FeeMode.Subsidized); // the market's Sync reaches the take-profit line
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.Exited);
        assertGt(weth.balanceOf(follower), followerWeth, "back with more than the copy cost");
        assertEq(IERC20(token).balanceOf(address(executor)), 0, "the whole position is sold");

        _react(FeeMode.Subsidized); // PositionClosed
        assertEq(reactive.poolOf(token), address(0), "no longer tracked");
    }

    /// A slide through the stop-loss line, a tenth of the holder's tokens at a time: the trade that crosses it is
    /// close to the one before, so the stop loss sells at once.
    function test_stopLoss_slowSlide_isFollowedAtOnce() public {
        (address token,) = _launch();
        _holderBuysFirst(token);
        _copied(token);
        uint256 chunk = IERC20(token).balanceOf(holder) / 10;
        uint256 soldAt;
        for (uint256 i = 1; i <= 10 && soldAt == 0; ++i) {
            _sellAs(holder, token, chunk);
            _react(FeeMode.Subsidized);
            Handled[] memory h = _handled();
            if (h.length == 0) continue;
            assertEq(h.length, 1);
            _assertStatus(h[0].status, IWingmanExecutor.Status.Exited);
            soldAt = i;
        }
        emit log_named_uint("sold after the holder's tenth number", soldAt);
        assertGt(soldAt, 0, "sold on the way down");
        assertEq(IERC20(token).balanceOf(address(executor)), 0);
    }

    /// A crash in one trade, far under the price before it: the first stop loss is held back, and once the crash
    /// has stood for a window the next trade sells the position at the crash's price.
    function test_stopLoss_crash_waitsForAPriceThatStood() public {
        (address token,) = _launch();
        _holderBuysFirst(token);
        _copied(token);
        _holderSellsAll(token);
        _react(FeeMode.Subsidized);
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.ExitSlippage);

        vm.warp(vm.getBlockTimestamp() + 21);
        _trade(makeAddr("dip buyer"), token, 0.00001 ether); // still under the line
        _react(FeeMode.Subsidized);
        h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.Exited);
    }

    /// Stop-loss hunting: a dump through the line, bought back before it stood for a window. The stop loss is held
    /// back, nothing more is asked once the price is back over the line, and the position stays.
    function test_stopLoss_huntIsBlocked_andThePositionStays() public {
        (address token,) = _launch();
        _holderBuysFirst(token);
        _copied(token);
        (uint256 held,,) = executor.positionOf(token);
        uint256 proceeds = _holderSellsAll(token);
        _react(FeeMode.Subsidized);
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.ExitSlippage);

        _trade(holder, token, proceeds); // bought back: over the line again
        _react(FeeMode.Subsidized);
        assertEq(_countEmitted(Config.SYSTEM_CONTRACT, OmniConstants.TOPIC_CALLBACK_REQUEST), 0, "nothing asked");
        (uint256 stillHeld,,) = executor.positionOf(token);
        assertEq(stillHeld, held, "the position stays");
    }

    // ---------------------------------------------------------------- the leader's exit, estimated after its sale

    /// The review's case: the leader dumps far more than our floor allows. With a 10% floor, the reserves before the
    /// sale (the benchmark before this design) would block the exit, the four-times dump being about 17% under
    /// them; the estimate after the leader's own sale lets it through.
    function test_leaderDeepDump_isStillFollowed() public {
        WingmanExecutor.Limits memory limits = _demoLimits();
        limits.exitSlippageBps = 1000;
        _setLimits(limits);
        (address token,) = _launch();
        _copied(token);
        for (uint256 i; i < 3; ++i) {
            _leaderBuys(token);
            _react(FeeMode.Subsidized); // copies refused as Holding
        }
        _leaderSellsAll(token);
        _react(FeeMode.Subsidized);
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.Exited);
    }

    /// A sandwich on the leader's exit: someone dumps before our callback lands, so the exit is held back by its
    /// floor, then buys back. Once the cooldown has passed, the next trade with the price back at the estimate
    /// retries the exit, and it goes through. The stop loss is off so that only the leader exit is in play.
    function test_sandwichedLeaderExit_retriesOnceThePriceIsBack() public {
        WingmanExecutor.Limits memory limits = _demoLimits();
        limits.stopLossBps = 10_000;
        _setLimits(limits);
        (address token,) = _launch();
        _holderBuysFirst(token);
        _copied(token);
        _leaderSellsAll(token);
        uint256 proceeds = _holderSellsAll(token); // lands before our callback
        _react(FeeMode.Subsidized);
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.ExitSlippage);

        _trade(holder, token, proceeds);
        _react(FeeMode.Subsidized);
        assertEq(_countEmitted(Config.SYSTEM_CONTRACT, OmniConstants.TOPIC_CALLBACK_REQUEST), 0, "cooling down");

        vm.warp(vm.getBlockTimestamp() + 21);
        // The holder's round trip paid fees into the pool, leaving the price a little under the estimate.
        _trade(makeAddr("buyer"), token, 0.00002 ether);
        _react(FeeMode.Subsidized);
        h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.Exited);
    }

    /// The leader moves its tokens to another wallet of its own: no sale in our pool, a looser floor, still out.
    function test_leaderMovesTokensToAnotherWallet_isStillFollowed() public {
        (address token,) = _launch();
        _copied(token);
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        uint256 tokens = IERC20(token).balanceOf(leader);
        vm.prank(leader);
        assertTrue(IERC20(token).transfer(makeAddr("leader's other wallet"), tokens));
        _switchToChain(Config.LASNA_CHAIN_ID);

        _react(FeeMode.Subsidized);
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.Exited);
    }

    // ---------------------------------------------------------------- following

    function test_stopFollowing_thenResume() public {
        (address first,) = _launch();
        vm.prank(follower);
        reactive.stopFollowing();
        _leaderBuys(first);
        _react(FeeMode.Subsidized);
        assertEq(_countEmitted(Config.SYSTEM_CONTRACT, OmniConstants.TOPIC_CALLBACK_REQUEST), 0, "not copied");

        vm.prank(follower);
        reactive.resumeFollowing();
        (address second,) = _launch();
        _leaderBuys(second);
        _react(FeeMode.Subsidized);
        Handled[] memory h = _handled();
        assertEq(h.length, 1);
        _assertStatus(h[0].status, IWingmanExecutor.Status.Bought);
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

    /// @dev The leader buys `token` and the loop copies it: the copy buy, then PositionOpened, which starts the
    ///      tracking and the pool's Sync subscription.
    function _copied(address token) internal {
        _leaderBuys(token);
        _react(FeeMode.Subsidized); // the copy buy
        _react(FeeMode.Subsidized); // PositionOpened
    }

    /// @dev `account` buys `token` for `eth` through the router.
    function _trade(address account, address token, uint256 eth) internal {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        hoax(account, eth);
        router.buy{ value: eth }(token, 0);
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    /// @dev The holder buys before the leader, to dump on the position later.
    function _holderBuysFirst(address token) internal {
        _trade(holder, token, HOLDER_BUY);
    }

    /// @dev `account` sells `tokens` of `token` through a fresh address, since the router sells a caller's whole
    ///      balance.
    function _sellAs(address account, address token, uint256 tokens) internal {
        address seller = makeAddr(string.concat("seller ", vm.toString(++sellers)));
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        vm.prank(account);
        assertTrue(IERC20(token).transfer(seller, tokens));
        vm.startPrank(seller);
        IERC20(token).approve(address(router), tokens);
        router.sell(token, 0);
        vm.stopPrank();
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    /// @dev The holder sells its whole balance; returns the ETH it got.
    function _holderSellsAll(address token) internal returns (uint256 eth) {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        vm.startPrank(holder);
        IERC20(token).approve(address(router), type(uint256).max);
        eth = router.sell(token, 0);
        vm.stopPrank();
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    function _demoLimits() internal pure returns (WingmanExecutor.Limits memory) {
        return WingmanExecutor.Limits({
            maxPerTrade: DemoConfig.MAX_PER_TRADE,
            dailyCap: DemoConfig.DAILY_CAP,
            minLeaderWeth: DemoConfig.MIN_LEADER_WETH,
            maxDriftBps: DemoConfig.MAX_DRIFT_BPS,
            maxPositions: DemoConfig.MAX_POSITIONS,
            exitSlippageBps: DemoConfig.EXIT_SLIPPAGE_BPS,
            takeProfitBps: DemoConfig.TAKE_PROFIT_BPS,
            stopLossBps: DemoConfig.STOP_LOSS_BPS
        });
    }

    /// @dev The follower sets the executor's limits; positions opened afterwards take their prices from them.
    function _setLimits(WingmanExecutor.Limits memory limits) internal {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        vm.prank(follower);
        executor.setLimits(limits);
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
