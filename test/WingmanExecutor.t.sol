// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Test, Vm, console2 } from "forge-std/Test.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { DemoConfig } from "../script/DemoConfig.sol";
import { WingmanExecutor } from "../src/WingmanExecutor.sol";
import { Launchpad } from "../src/demo/Launchpad.sol";
import { MemeToken } from "../src/demo/MemeToken.sol";
import { V2Factory } from "../src/demo/V2Factory.sol";
import { V2Pair } from "../src/demo/V2Pair.sol";
import { V2Router } from "../src/demo/V2Router.sol";
import { IUniswapV2Factory, IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "../src/interfaces/IWingmanExecutor.sol";
import { GasBurnerPool, MalformedPool, MockFactory, StoragePool } from "./mocks/FakePools.sol";
import { MockCallbackProxy } from "./mocks/MockCallbackProxy.sol";
import { WETH } from "./mocks/WETH.sol";

/// @notice WingmanExecutor's copy-buy callback, called the way the callback proxy calls it. The pools are the real
///         demo market, so every check runs against real V2 state.
contract WingmanExecutorTest is Test {
    uint256 internal constant POOL_ETH = 1 ether;
    uint256 internal constant LEADER_BUY = 0.01 ether;

    address internal reactive = makeAddr("reactive");
    address internal follower = makeAddr("follower");
    address internal leader = makeAddr("leader");
    address internal market = makeAddr("market");

    MockCallbackProxy internal proxy;
    WETH internal weth;
    V2Factory internal factory;
    Launchpad internal launchpad;
    V2Router internal router;
    WingmanExecutor internal executor;
    uint256 internal nonce;

    function setUp() public {
        proxy = new MockCallbackProxy();
        weth = new WETH();
        factory = new V2Factory();
        _rebuild();
    }

    // ---------------------------------------------------------------- buying

    function test_buy_copiesLeaderAtPoolPrice() public {
        _useWethAt(address(0x1000)); // WETH is token0
        (address token, address pool) = _launch(POOL_ETH);
        assertEq(IUniswapV2Pair(pool).token0(), address(weth));
        IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
        (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
        uint256 expectedOut = _v2AmountOut(0.005 ether, wethReserve, tokenReserve);
        uint256 followerWeth = weth.balanceOf(follower);

        vm.expectEmit(address(executor));
        emit IWingmanExecutor.CallbackHandled(swap.eventId, swap.txHash, swap.logIndex, IWingmanExecutor.Status.Bought);
        vm.recordLogs();
        vm.prank(address(proxy));
        executor.onLeaderSwap(reactive, swap);

        assertEq(weth.balanceOf(follower), followerWeth - 0.005 ether, "WETH comes from the owner");
        assertEq(IERC20(token).balanceOf(address(executor)), expectedOut, "tokens go to the executor");
        assertEq(weth.balanceOf(address(executor)), 0, "WETH never stays in the executor");
        assertEq(executor.openPositions(), 1);
        assertEq(executor.spentToday(), 0.005 ether);

        // Our average price 0.005 ether / expectedOut as UQ112x112, moved +50% and -30%, rounded once.
        uint256 takeProfit = 0.005 ether * 2 ** 112 * 15_000 / (expectedOut * 10_000);
        uint256 stopLoss = 0.005 ether * 2 ** 112 * 7000 / (expectedOut * 10_000);
        Vm.Log memory opened =
            _findLog(vm.getRecordedLogs(), address(executor), IWingmanExecutor.PositionOpened.selector);
        assertEq(opened.topics[1], bytes32(uint256(uint160(token))));
        assertEq(opened.topics[2], bytes32(uint256(uint160(pool))));
        assertEq(
            opened.data,
            abi.encode(
                0.005 ether,
                expectedOut,
                wethReserve + 0.005 ether, // reserve0: the WETH side after our buy
                tokenReserve - expectedOut,
                takeProfit,
                stopLoss
            )
        );
        (uint256 tokens, uint256 takeProfitPrice, uint256 stopLossPrice) = executor.positionOf(token);
        assertEq(tokens, expectedOut);
        assertEq(takeProfitPrice, takeProfit);
        assertEq(stopLossPrice, stopLoss);
    }

    /// @dev PositionOpened reports the pool's own reserves after the buy, in the pool's order: WingmanReactive's first
    ///      exit benchmark. WETH is token1 here, so reserve1 is the WETH side.
    function test_buy_reportsReservesAfterTheBuy_withWethAsToken1() public {
        _useWethAt(address(type(uint160).max));
        (address token, address pool) = _launch(POOL_ETH);
        IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
        vm.recordLogs();
        vm.prank(address(proxy));
        executor.onLeaderSwap(reactive, swap);
        Vm.Log memory opened =
            _findLog(vm.getRecordedLogs(), address(executor), IWingmanExecutor.PositionOpened.selector);
        (,, uint112 reported0, uint112 reported1,,) =
            abi.decode(opened.data, (uint256, uint256, uint112, uint112, uint256, uint256));
        (uint112 reserve0, uint112 reserve1,) = IUniswapV2Pair(pool).getReserves();
        assertEq(reported0, reserve0, "token side");
        assertEq(reported1, reserve1, "WETH side");
    }

    /// @dev The largest take profit and a 100% stop loss still price a position.
    function test_buy_atTheLimitsExtremes_stillPricesThePosition() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        limits.takeProfitBps = executor.MAX_TAKE_PROFIT_BPS();
        limits.stopLossBps = 10_000;
        _setLimits(limits);
        (address token,) = _launch(POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
        (, uint256 takeProfitPrice, uint256 stopLossPrice) = executor.positionOf(token);
        assertGt(takeProfitPrice, 0);
        assertEq(stopLossPrice, 0, "a 100% stop loss is a price of zero");
    }

    function test_buy_worksWithWethAsToken1() public {
        _useWethAt(address(type(uint160).max));
        (address token, address pool) = _launch(POOL_ETH);
        assertEq(IUniswapV2Pair(pool).token1(), address(weth));
        _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
        assertGt(IERC20(token).balanceOf(address(executor)), 0);
    }

    function test_buy_sizeIsLeaderAmountCappedAtMaxPerTrade() public {
        (address big,) = _launch(POOL_ETH);
        (address small,) = _launch(POOL_ETH);
        uint256 before = weth.balanceOf(follower);
        _assertStatus(_deliver(_leaderBuys(big, 0.01 ether)), IWingmanExecutor.Status.Bought);
        assertEq(before - weth.balanceOf(follower), 0.005 ether, "capped at maxPerTrade");
        _assertStatus(_deliver(_leaderBuys(small, 0.002 ether)), IWingmanExecutor.Status.Bought);
        assertEq(before - weth.balanceOf(follower), 0.007 ether, "same as the leader below the cap");
    }

    // ---------------------------------------------------------------- who may call

    function test_callback_onlyFromCallbackProxy() public {
        (address token,) = _launch(POOL_ETH);
        IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, stranger, address(proxy)));
        executor.onLeaderSwap(reactive, swap);
    }

    function test_callback_onlyFromWingmanReactive() public {
        (address token,) = _launch(POOL_ETH);
        IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
        address impostor = makeAddr("impostor");
        vm.prank(address(proxy));
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, impostor, reactive));
        executor.onLeaderSwap(impostor, swap);
    }

    function test_sameEventIsHandledOnce() public {
        (address token,) = _launch(POOL_ETH);
        IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
        _assertStatus(_deliver(swap), IWingmanExecutor.Status.Bought);
        uint256 afterFirst = weth.balanceOf(follower);
        _assertStatus(_deliver(swap), IWingmanExecutor.Status.Duplicate);
        assertEq(weth.balanceOf(follower), afterFirst, "no second buy");
        assertEq(executor.openPositions(), 1);
    }

    // ---------------------------------------------------------------- pool and token checks

    function test_skips_unregisteredCloneOfAPool() public {
        (address token, address pool) = _launch(POOL_ETH);
        IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
        // Same V2Pair code over the same tokens, but not created by the factory.
        swap.pool = address(new V2Pair(IUniswapV2Pair(pool).token0(), IUniswapV2Pair(pool).token1()));
        uint256 before = weth.balanceOf(follower);
        _assertStatus(_deliver(swap), IWingmanExecutor.Status.NotFactoryPool);
        assertEq(weth.balanceOf(follower), before, "no WETH leaves the owner");
    }

    function test_skips_poolThatBurnsGas() public {
        IWingmanExecutor.LeaderSwap memory swap = _newSwap(address(new GasBurnerPool()), LEADER_BUY, 0, 0, 1);
        vm.expectEmit(address(executor));
        emit IWingmanExecutor.CallbackHandled(
            swap.eventId, swap.txHash, swap.logIndex, IWingmanExecutor.Status.NotFactoryPool
        );
        vm.prank(address(proxy));
        uint256 gasBefore = gasleft();
        executor.onLeaderSwap{ gas: 1_000_000 }(reactive, swap);
        assertLt(gasBefore - gasleft(), 150_000, "a fake pool cannot burn the callback's gas limit");
    }

    function test_skips_poolWithMalformedReturnData() public {
        _assertStatus(
            _deliver(_newSwap(address(new MalformedPool()), LEADER_BUY, 0, 0, 1)),
            IWingmanExecutor.Status.NotFactoryPool
        );
    }

    /// @dev Real Uniswap V2 pairs keep token0/token1 in storage; a cold read must fit the gas cap.
    function test_poolReads_fitStorageBasedPool() public {
        MemeToken unlaunched = new MemeToken("X", "X", 1e27);
        StoragePool pool = new StoragePool(address(weth), address(unlaunched));
        MockFactory mockFactory = new MockFactory();
        mockFactory.setPair(address(weth), address(unlaunched), address(pool));
        executor = _deployExecutor(IUniswapV2Factory(address(mockFactory)));
        vm.cool(address(pool));
        // Getting as far as the launchpad check proves both reads succeeded.
        _assertStatus(_deliver(_newSwap(address(pool), LEADER_BUY, 0, 0, 1)), IWingmanExecutor.Status.NotLaunched);
    }

    function test_skips_poolWithoutWeth() public {
        (address a,) = _launch(POOL_ETH);
        (address b,) = _launch(POOL_ETH);
        address pool = factory.createPair(a, b);
        _assertStatus(_deliver(_newSwap(pool, LEADER_BUY, 0, 0, 1)), IWingmanExecutor.Status.NotWethPool);
    }

    function test_skips_tokenNotFromLaunchpad() public {
        // Same MemeToken code with a real WETH pool, but issued by someone else.
        MemeToken lookalike = new MemeToken("Meme", "MEME", 1e27);
        address pool = factory.createPair(address(lookalike), address(weth));
        lookalike.transfer(pool, 1e27);
        vm.deal(address(this), POOL_ETH);
        weth.deposit{ value: POOL_ETH }();
        weth.transfer(pool, POOL_ETH);
        IUniswapV2Pair(pool).sync();
        _assertStatus(_deliver(_leaderBuys(address(lookalike), LEADER_BUY)), IWingmanExecutor.Status.NotLaunched);
    }

    function test_skippedEventStaysHandled() public {
        (address a,) = _launch(POOL_ETH);
        (address b,) = _launch(POOL_ETH);
        IWingmanExecutor.LeaderSwap memory swap = _newSwap(factory.createPair(a, b), LEADER_BUY, 0, 0, 1);
        _assertStatus(_deliver(swap), IWingmanExecutor.Status.NotWethPool);
        _assertStatus(_deliver(swap), IWingmanExecutor.Status.Duplicate);
    }

    // ---------------------------------------------------------------- the leader's trade

    function test_skips_swapThatIsNotAPureBuy() public {
        (address token, address pool) = _launch(POOL_ETH);
        _leaderBuys(token, LEADER_BUY); // the leader holds tokens, so only the trade's shape can fail
        // The leader sells: tokens in, WETH out.
        _assertStatus(_deliver(_swapFor(pool, token, 0, 1e24, 0.001 ether, 0)), IWingmanExecutor.Status.NotBuy);
        // WETH and tokens both paid in.
        _assertStatus(_deliver(_swapFor(pool, token, LEADER_BUY, 1e24, 0, 1e24)), IWingmanExecutor.Status.NotBuy);
    }

    function test_skips_leaderBuyBelowThreshold_butBuysAtIt() public {
        (address a,) = _launch(POOL_ETH);
        (address b,) = _launch(POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(a, 0.001 ether - 1)), IWingmanExecutor.Status.LeaderTooSmall);
        _assertStatus(_deliver(_leaderBuys(b, 0.001 ether)), IWingmanExecutor.Status.Bought);
    }

    function test_skips_whenLeaderNoLongerHoldsTheBuy() public {
        (address token,) = _launch(POOL_ETH);
        IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
        vm.prank(leader);
        IERC20(token).transfer(makeAddr("elsewhere"), 1); // moving out even one unit counts
        _assertStatus(_deliver(swap), IWingmanExecutor.Status.LeaderSold);
    }

    // ---------------------------------------------------------------- the follower's limits

    function test_skips_tokenAlreadyHeld() public {
        (address token,) = _launch(POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
        _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Holding);
    }

    function test_skips_whenPositionsAreFull() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        limits.maxPositions = 1;
        _setLimits(limits);
        (address a,) = _launch(POOL_ETH);
        (address b,) = _launch(POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(a, LEADER_BUY)), IWingmanExecutor.Status.Bought);
        _assertStatus(_deliver(_leaderBuys(b, LEADER_BUY)), IWingmanExecutor.Status.MaxPositions);
    }

    function test_skips_overDailyCap_thenNextUtcDayBuys() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        limits.dailyCap = 0.01 ether; // two buys of 0.005
        _setLimits(limits);
        (address a,) = _launch(POOL_ETH);
        (address b,) = _launch(POOL_ETH);
        (address c,) = _launch(POOL_ETH);
        vm.warp(10 days + 23 hours);
        _assertStatus(_deliver(_leaderBuys(a, LEADER_BUY)), IWingmanExecutor.Status.Bought);
        _assertStatus(_deliver(_leaderBuys(b, LEADER_BUY)), IWingmanExecutor.Status.Bought); // exactly at the cap
        _assertStatus(_deliver(_leaderBuys(c, LEADER_BUY)), IWingmanExecutor.Status.DailyCap);
        vm.warp(11 days); // midnight UTC
        _assertStatus(_deliver(_leaderBuys(c, LEADER_BUY)), IWingmanExecutor.Status.Bought);
        assertEq(executor.spentToday(), 0.005 ether);
    }

    function test_skips_withoutEnoughAllowance_thenBuysAtExactAllowance() public {
        (address a,) = _launch(POOL_ETH);
        (address b,) = _launch(POOL_ETH);
        vm.prank(follower);
        weth.approve(address(executor), 0.005 ether - 1);
        uint256 before = weth.balanceOf(follower);
        _assertStatus(_deliver(_leaderBuys(a, LEADER_BUY)), IWingmanExecutor.Status.NoFunds);
        assertEq(weth.balanceOf(follower), before);
        vm.prank(follower);
        weth.approve(address(executor), 0.005 ether);
        _assertStatus(_deliver(_leaderBuys(b, LEADER_BUY)), IWingmanExecutor.Status.Bought);
    }

    function test_skips_withoutEnoughWethBalance() public {
        (address a,) = _launch(POOL_ETH);
        uint256 balance = weth.balanceOf(follower); // read first: a call inside the arguments would use up the prank
        vm.prank(follower);
        weth.transfer(makeAddr("cold wallet"), balance - (0.005 ether - 1));
        _assertStatus(_deliver(_leaderBuys(a, LEADER_BUY)), IWingmanExecutor.Status.NoFunds);
    }

    // ---------------------------------------------------------------- price

    function test_skips_whenPricePumpedPastDrift() public {
        (address token,) = _launch(POOL_ETH);
        IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
        hoax(market, 0.2 ether);
        router.buy{ value: 0.2 ether }(token, 0); // someone pumps the pool before the callback lands
        uint256 before = weth.balanceOf(follower);
        _assertStatus(_deliver(swap), IWingmanExecutor.Status.PriceDrift);
        assertEq(weth.balanceOf(follower), before);
    }

    /// @dev The demo's real numbers: the leader's buy has already lifted the price when ours lands. This test is where
    ///      DemoConfig.MAX_DRIFT_BPS comes from: it must clear the demo drift with 500 bps to spare, and a limit just
    ///      under the demo drift must reject the same buy.
    function test_demoNumbers_copyBuyIsBoughtWithRoomToSpare() public {
        WingmanExecutor.Limits memory demo = _demoLimits();
        _setLimits(demo);
        (address token,) = _launch(DemoConfig.POOL_ETH);
        IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, DemoConfig.LEADER_BUY);
        uint256 leaderTokens = IERC20(token).balanceOf(leader);
        uint256 snapshot = vm.snapshotState();

        vm.expectEmit(address(executor));
        emit IWingmanExecutor.CallbackHandled(swap.eventId, swap.txHash, swap.logIndex, IWingmanExecutor.Status.Bought);
        vm.prank(address(proxy));
        uint256 gasBefore = gasleft();
        executor.onLeaderSwap(reactive, swap);
        console2.log("demo copy-buy callback gas:", gasBefore - gasleft());

        uint256 ourTokens = IERC20(token).balanceOf(address(executor));
        // How much more we paid per token than the leader, in bps.
        uint256 driftBps =
            DemoConfig.MAX_PER_TRADE * leaderTokens * 10_000 / (DemoConfig.LEADER_BUY * ourTokens) - 10_000;
        console2.log("demo drift bps:", driftBps);
        assertLe(driftBps + 500, DemoConfig.MAX_DRIFT_BPS, "room for one more small trade");

        vm.revertToState(snapshot);
        demo.maxDriftBps = driftBps - 100;
        _setLimits(demo);
        _assertStatus(_deliver(swap), IWingmanExecutor.Status.PriceDrift);
    }

    /// @dev The reverse case: a leader buy of 10% of the demo pool lifts the price too far to follow at the default.
    function test_demoNumbers_biggerLeaderBuyIsPriceDrift() public {
        _setLimits(_demoLimits());
        (address token,) = _launch(DemoConfig.POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(token, 4 * DemoConfig.LEADER_BUY)), IWingmanExecutor.Status.PriceDrift);
    }

    // ---------------------------------------------------------------- owner

    function test_setLimits_onlyOwner() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        limits.maxPositions = 1;
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(WingmanExecutor.NotOwner.selector);
        executor.setLimits(limits);

        vm.expectEmit(address(executor));
        emit WingmanExecutor.LimitsSet(limits);
        _setLimits(limits);
        (,,,, uint256 maxPositions,,,) = executor.limits();
        assertEq(maxPositions, 1);
    }

    function test_setLimits_rejectsDriftAbove100Percent() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        limits.maxDriftBps = 10_001;
        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.MaxDriftTooHigh.selector);
        executor.setLimits(limits);
        limits.maxDriftBps = 10_000; // exactly 100% is allowed
        _setLimits(limits);
    }

    /// @dev A zero cap would size every copy buy at zero, so it is refused when set rather than skipped on every buy.
    function test_setLimits_rejectsZeroMaxPerTrade() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        limits.maxPerTrade = 0;
        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.ZeroMaxPerTrade.selector);
        executor.setLimits(limits);
    }

    function test_setLimits_rejectsExitSlippageAbove100Percent() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        limits.exitSlippageBps = 10_001;
        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.ExitSlippageTooHigh.selector);
        executor.setLimits(limits);
        limits.exitSlippageBps = 10_000; // sell at any price
        _setLimits(limits);
    }

    function test_setLimits_rejectsStopLossAbove100Percent() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        limits.stopLossBps = 10_001;
        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.StopLossTooHigh.selector);
        executor.setLimits(limits);
        limits.stopLossBps = 10_000; // a stop-loss price of zero
        _setLimits(limits);
    }

    function test_setLimits_rejectsTakeProfitOutOfRange() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        uint256 max = executor.MAX_TAKE_PROFIT_BPS(); // read first: a call inside the arguments would use up the prank
        limits.takeProfitBps = 0;
        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.TakeProfitOutOfRange.selector);
        executor.setLimits(limits);
        limits.takeProfitBps = max + 1;
        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.TakeProfitOutOfRange.selector);
        executor.setLimits(limits);
        limits.takeProfitBps = max;
        _setLimits(limits);
    }

    // ---------------------------------------------------------------- fees

    function test_withdrawEth_onlyOwner_onlyToOwner() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = payable(address(executor)).call{ value: 1 ether }(""); // anyone can top up the fee balance
        assertTrue(ok);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(WingmanExecutor.NotOwner.selector);
        executor.withdrawEth(1 ether);
        uint256 before = follower.balance;
        vm.prank(follower);
        executor.withdrawEth(0.4 ether);
        assertEq(follower.balance, before + 0.4 ether);
        assertEq(address(executor).balance, 0.6 ether);
    }

    function test_coverDebt_paysOnlyTheCallbackProxy() public {
        vm.deal(address(executor), 1 ether);
        proxy.setDebt(0.1 ether);
        vm.prank(makeAddr("anyone"));
        executor.coverDebt();
        assertEq(address(proxy).balance, 0.1 ether);
        assertEq(address(executor).balance, 0.9 ether);
    }

    function test_pay_onlyByTheCallbackProxy() public {
        vm.deal(address(executor), 1 ether);
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, stranger, address(proxy)));
        executor.pay(0.1 ether);
        vm.prank(address(proxy));
        executor.pay(0.05 ether);
        assertEq(address(proxy).balance, 0.05 ether);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Deploys the launchpad, router and executor around the current WETH and factory, then gives the follower
    ///      1 WETH approved to the executor.
    function _rebuild() internal {
        launchpad = new Launchpad(factory, weth);
        router = new V2Router(factory, weth);
        executor = _deployExecutor(factory);
        hoax(follower, 1 ether);
        weth.deposit{ value: 1 ether }();
        vm.prank(follower);
        weth.approve(address(executor), type(uint256).max);
    }

    /// @dev Rebuilds the market around a WETH at a chosen address, to control which side of each pair it is on.
    function _useWethAt(address at) internal {
        deployCodeTo("WETH.sol:WETH", at);
        weth = WETH(at);
        _rebuild();
    }

    /// @dev The follower deploys, so the follower is the owner.
    function _deployExecutor(IUniswapV2Factory factory_) internal returns (WingmanExecutor) {
        vm.prank(follower);
        return new WingmanExecutor(
            IPayable(payable(address(proxy))), reactive, weth, factory_, launchpad, DemoConfig.FEE_BPS, _testLimits()
        );
    }

    function _testLimits() internal pure returns (WingmanExecutor.Limits memory) {
        return WingmanExecutor.Limits({
            maxPerTrade: 0.005 ether,
            dailyCap: 0.05 ether,
            minLeaderWeth: 0.001 ether,
            maxDriftBps: 2000,
            maxPositions: 3,
            exitSlippageBps: 2000,
            takeProfitBps: 5000,
            stopLossBps: 3000
        });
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

    /// @dev Tokens held for `token`'s position; zero means none.
    function _held(address token) internal view returns (uint256 tokens) {
        (tokens,,) = executor.positionOf(token);
    }

    function _setLimits(WingmanExecutor.Limits memory limits) internal {
        vm.prank(follower);
        executor.setLimits(limits);
    }

    function _launch(uint256 eth) internal returns (address token, address pool) {
        hoax(market, eth);
        (token, pool) = launchpad.launch{ value: eth }("Meme", "MEME");
    }

    /// @dev The leader buys through the router; returns the LeaderSwap that WingmanReactive would send for that Swap.
    function _leaderBuys(address token, uint256 eth) internal returns (IWingmanExecutor.LeaderSwap memory) {
        hoax(leader, eth);
        uint256 out = router.buy{ value: eth }(token, 0);
        return _swapFor(factory.getPair(token, address(weth)), token, eth, 0, 0, out);
    }

    /// @dev A LeaderSwap given in WETH and token terms, put on the pool's token0 and token1 sides.
    function _swapFor(address pool, address token, uint256 wethIn, uint256 tokenIn, uint256 wethOut, uint256 tokenOut)
        internal
        returns (IWingmanExecutor.LeaderSwap memory)
    {
        return address(weth) < token
            ? _newSwap(pool, wethIn, tokenIn, wethOut, tokenOut)
            : _newSwap(pool, tokenIn, wethIn, tokenOut, wethOut);
    }

    /// @dev Each swap gets its own eventId, txHash and logIndex, like distinct logs on chain.
    function _newSwap(address pool, uint256 amount0In, uint256 amount1In, uint256 amount0Out, uint256 amount1Out)
        internal
        returns (IWingmanExecutor.LeaderSwap memory)
    {
        ++nonce;
        return IWingmanExecutor.LeaderSwap({
            eventId: keccak256(abi.encode("event", nonce)),
            txHash: bytes32(nonce),
            logIndex: nonce,
            pool: pool,
            leader: leader,
            amount0In: amount0In,
            amount1In: amount1In,
            amount0Out: amount0Out,
            amount1Out: amount1Out
        });
    }

    /// @dev Delivers the callback the way the callback proxy does and returns the status in CallbackHandled.
    function _deliver(IWingmanExecutor.LeaderSwap memory swap) internal returns (IWingmanExecutor.Status) {
        vm.recordLogs();
        vm.prank(address(proxy));
        executor.onLeaderSwap(reactive, swap);
        return _handledStatus(vm.getRecordedLogs());
    }

    /// @dev The status in the executor's CallbackHandled among `logs`.
    function _handledStatus(Vm.Log[] memory logs) internal view returns (IWingmanExecutor.Status status) {
        Vm.Log memory handled = _findLog(logs, address(executor), IWingmanExecutor.CallbackHandled.selector);
        (, status) = abi.decode(handled.data, (uint256, IWingmanExecutor.Status));
    }

    /// @dev The first log in `logs` that `emitter` emitted with `topic0`; reverts if there is none.
    function _findLog(Vm.Log[] memory logs, address emitter, bytes32 topic0) internal pure returns (Vm.Log memory) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == topic0) {
                return logs[i];
            }
        }
        revert("log not found");
    }

    function _assertStatus(IWingmanExecutor.Status actual, IWingmanExecutor.Status expected) internal pure {
        assertEq(uint256(actual), uint256(expected), "status");
    }

    function _reserves(address pool, address token) internal view returns (uint256 tokenReserve, uint256 wethReserve) {
        (uint112 reserve0, uint112 reserve1,) = IUniswapV2Pair(pool).getReserves();
        (tokenReserve, wethReserve) = token < address(weth) ? (reserve0, reserve1) : (reserve1, reserve0);
    }

    /// @dev Uniswap V2's getAmountOut: the largest output that keeps x * y >= k after the 0.3% input fee.
    function _v2AmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        uint256 amountInWithFee = amountIn * 997;
        return amountInWithFee * reserveOut / (reserveIn * 1000 + amountInWithFee);
    }
}
