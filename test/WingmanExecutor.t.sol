// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { StdStorage, Test, Vm, console2, stdStorage } from "forge-std/Test.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { DemoConfig } from "../script/DemoConfig.sol";
import { WingmanExecutor } from "../src/WingmanExecutor.sol";
import { PoolPrice } from "../src/libraries/PoolPrice.sol";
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
    using stdStorage for StdStorage;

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

    // ---------------------------------------------------------------- exiting

    function test_exit_sellsWholePositionToOwner() public {
        _useWethAt(address(0x1000)); // WETH is token0
        (address token, address pool) = _launch(POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
        uint256 tokens = _held(token);
        (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
        uint256 expectedOut = _v2AmountOut(tokens, tokenReserve, wethReserve);
        uint256 followerWeth = weth.balanceOf(follower);
        IWingmanExecutor.Exit memory exit = _exitAt(token, pool);

        vm.expectEmit(address(executor));
        emit IWingmanExecutor.PositionClosed(token, pool, tokens, expectedOut);
        vm.expectEmit(address(executor));
        emit IWingmanExecutor.CallbackHandled(exit.eventId, exit.txHash, exit.logIndex, IWingmanExecutor.Status.Exited);
        vm.prank(address(proxy));
        executor.onExit(reactive, exit);

        assertEq(weth.balanceOf(follower), followerWeth + expectedOut, "the pool pays the owner");
        assertEq(IERC20(token).balanceOf(address(executor)), 0, "the whole position is sold");
        assertEq(weth.balanceOf(address(executor)), 0, "WETH never stays in the executor");
        assertEq(_held(token), 0);
        assertEq(executor.openPositions(), 0);
    }

    function test_exit_worksWithWethAsToken1() public {
        _useWethAt(address(type(uint160).max));
        (address token, address pool) = _launch(POOL_ETH);
        assertEq(IUniswapV2Pair(pool).token1(), address(weth));
        _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
        (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
        uint256 expectedOut = _v2AmountOut(_held(token), tokenReserve, wethReserve);
        uint256 followerWeth = weth.balanceOf(follower);

        _assertStatus(_deliverExit(_exitAt(token, pool)), IWingmanExecutor.Status.Exited);
        assertEq(weth.balanceOf(follower), followerWeth + expectedOut, "the pool pays the owner");
        assertEq(_held(token), 0);
    }

    /// @dev With no slippage allowed and nothing traded since the benchmark, the sale brings exactly the minimum.
    function test_exit_sellsWhenOutEqualsTheMinimum() public {
        WingmanExecutor.Limits memory limits = _testLimits();
        limits.exitSlippageBps = 0;
        _setLimits(limits);
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        _assertStatus(_deliverExit(_exitAt(token, pool)), IWingmanExecutor.Status.Exited);
    }

    /// @dev The recorded reserves say the pool held twice the WETH: twice today's price, far more than exitSlippageBps
    ///      above it. Nothing is sold, and a later event can still exit.
    function test_exit_belowSlippage_keepsThePositionAndCanExitLater() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        uint256 tokens = _held(token);
        uint256 followerWeth = weth.balanceOf(follower);
        IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
        if (address(weth) < token) exit.reserve0 *= 2;
        else exit.reserve1 *= 2;

        _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.ExitSlippage);
        assertEq(_held(token), tokens, "the position stays");
        assertEq(executor.openPositions(), 1);
        assertEq(weth.balanceOf(follower), followerWeth, "nothing sold");

        _assertStatus(_deliverExit(_exitAt(token, pool)), IWingmanExecutor.Status.Exited);
    }

    /// @dev Nothing in the loop sends zero reserves, but a benchmark of zero would let the sale accept any price, and
    ///      this is where the follower's money moves: without a benchmark, nothing is sold.
    function test_exit_withoutBenchmark_doesNotSell() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        uint256 tokens = _held(token);
        uint256 followerWeth = weth.balanceOf(follower);
        IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
        exit.reserve0 = 0;
        exit.reserve1 = 0;

        _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.ExitSlippage);
        assertEq(_held(token), tokens, "the position stays");
        assertEq(weth.balanceOf(follower), followerWeth, "nothing sold");
    }

    function test_exit_withoutPosition_isNoPosition() public {
        (address token, address pool) = _launch(POOL_ETH);
        _assertStatus(_deliverExit(_exitAt(token, pool)), IWingmanExecutor.Status.NoPosition); // never bought
        _deliver(_leaderBuys(token, LEADER_BUY));
        _assertStatus(_deliverExit(_exitAt(token, pool)), IWingmanExecutor.Status.Exited);
        _assertStatus(_deliverExit(_exitAt(token, pool)), IWingmanExecutor.Status.NoPosition); // already sold
    }

    function test_exit_sameEventIsHandledOnce() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
        _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.Exited);
        _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.Duplicate);
    }

    function test_exit_onlyFromCallbackProxy() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, stranger, address(proxy)));
        executor.onExit(reactive, exit);
    }

    function test_exit_onlyFromWingmanReactive() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
        address impostor = makeAddr("impostor");
        vm.prank(address(proxy));
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, impostor, reactive));
        executor.onExit(impostor, exit);
    }

    function test_exit_thenTheSameTokenCanBeBoughtAgain() public {
        (address token, address pool) = _launch(POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
        _assertStatus(_deliverExit(_exitAt(token, pool)), IWingmanExecutor.Status.Exited);
        _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
    }

    // ---------------------------------------------------------------- take profit and stop loss

    /// @dev On arrival a take profit only needs the price still at its line: no floor, so a benchmark far above the
    ///      pool's price does not stop it.
    function test_exit_takeProfitAboveTheLine_sellsWithoutAFloor() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        _pump(token, 0.3 ether);
        uint256 tokens = _held(token);
        (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
        uint256 expectedOut = _v2AmountOut(tokens, tokenReserve, wethReserve);
        uint256 followerWeth = weth.balanceOf(follower);
        IWingmanExecutor.Exit memory exit = _exitAs(IWingmanExecutor.ExitKind.TakeProfit, token, pool);
        if (address(weth) < token) exit.reserve0 *= 10;
        else exit.reserve1 *= 10;

        _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.Exited);
        assertEq(weth.balanceOf(follower), followerWeth + expectedOut, "the pool pays the owner");
        assertEq(_held(token), 0);
    }

    /// @dev The price fell back under the line before the callback landed: nothing is sold, and a later take profit
    ///      can still sell.
    function test_exit_takeProfitBelowTheLine_isTriggerNotMet() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        uint256 tokens = _held(token);
        uint256 followerWeth = weth.balanceOf(follower);

        _assertStatus(
            _deliverExit(_exitAs(IWingmanExecutor.ExitKind.TakeProfit, token, pool)),
            IWingmanExecutor.Status.TriggerNotMet
        );
        assertEq(_held(token), tokens, "the position stays");
        assertEq(executor.openPositions(), 1);
        assertEq(weth.balanceOf(follower), followerWeth, "nothing sold");

        _pump(token, 0.3 ether);
        _assertStatus(
            _deliverExit(_exitAs(IWingmanExecutor.ExitKind.TakeProfit, token, pool)), IWingmanExecutor.Status.Exited
        );
    }

    /// @dev A price exactly at the take-profit line has reached it (PoolPrice.atOrAbove), as WingmanReactive judges
    ///      it. No trade lands exactly on a line, so the line is written into the position instead.
    function test_exit_takeProfitExactlyAtTheLine_sells() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        _setTakeProfitPrice(token, _spotNow(pool, token));
        _assertStatus(
            _deliverExit(_exitAs(IWingmanExecutor.ExitKind.TakeProfit, token, pool)), IWingmanExecutor.Status.Exited
        );

        (address other, address otherPool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(other, LEADER_BUY));
        _setTakeProfitPrice(other, _spotNow(otherPool, other) + 1);
        _assertStatus(
            _deliverExit(_exitAs(IWingmanExecutor.ExitKind.TakeProfit, other, otherPool)),
            IWingmanExecutor.Status.TriggerNotMet
        );
    }

    /// @dev Under the stop-loss line, the sale only has to clear the floor from the payload's benchmark.
    function test_exit_stopLossBelowTheLine_sellsWithinTheFloor() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        _dump(token, 5e26);
        uint256 tokens = _held(token);
        (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
        uint256 expectedOut = _v2AmountOut(tokens, tokenReserve, wethReserve);
        uint256 followerWeth = weth.balanceOf(follower);

        _assertStatus(
            _deliverExit(_exitAs(IWingmanExecutor.ExitKind.StopLoss, token, pool)), IWingmanExecutor.Status.Exited
        );
        assertEq(weth.balanceOf(follower), followerWeth + expectedOut, "the pool pays the owner");
    }

    /// @dev A stop loss whose benchmark is the price before a deep dump: the sale is far below the floor, so nothing
    ///      is sold. This is what stops a dump that did not stand from filling a stop loss.
    function test_exit_stopLossBelowTheFloor_isExitSlippage() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        IWingmanExecutor.Exit memory beforeDump = _exitAs(IWingmanExecutor.ExitKind.StopLoss, token, pool);
        _dump(token, 5e26);
        uint256 tokens = _held(token);
        uint256 followerWeth = weth.balanceOf(follower);

        _assertStatus(_deliverExit(beforeDump), IWingmanExecutor.Status.ExitSlippage);
        assertEq(_held(token), tokens, "the position stays");
        assertEq(weth.balanceOf(follower), followerWeth, "nothing sold");
    }

    /// @dev The price climbed back over the stop-loss line before the callback landed: nothing is sold.
    function test_exit_stopLossAboveTheLine_isTriggerNotMet() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        uint256 tokens = _held(token);
        _assertStatus(
            _deliverExit(_exitAs(IWingmanExecutor.ExitKind.StopLoss, token, pool)),
            IWingmanExecutor.Status.TriggerNotMet
        );
        assertEq(_held(token), tokens, "the position stays");
    }

    /// @dev The most pessimistic leader-exit estimate (1 wei of WETH against a full uint112 of tokens) rounds the
    ///      benchmark to zero: no floor, the same as exitSlippageBps at 100%. It must sell, not refuse.
    function test_exit_benchmarkRoundingToZero_stillSells() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
        (exit.reserve0, exit.reserve1) =
            PoolPrice.inPoolOrder(1, type(uint112).max, PoolPrice.wethIsToken0(address(weth), token));

        _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.Exited);
        assertEq(_held(token), 0);
    }

    /// @dev WingmanReactive never sends a benchmark with an empty side; one that does is refused rather than read as
    ///      "no floor".
    function test_exit_oneReserveZero_isExitSlippage() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
        if (address(weth) < token) exit.reserve0 = 0;
        else exit.reserve1 = 0;

        _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.ExitSlippage);
        assertGt(_held(token), 0, "the position stays");
    }

    /// @dev Where DemoConfig.PUMP_ETH comes from: after the demo copy, the market's buy of PUMP_ETH lifts the price
    ///      past the +50% take profit, and the copy comes back with a profit (the spec estimates 0.0000327 WETH).
    function test_demoNumbers_pumpCrossesTheTakeProfit() public {
        _setLimits(_demoLimits());
        (address token, address pool) = _launch(DemoConfig.POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(token, DemoConfig.LEADER_BUY)), IWingmanExecutor.Status.Bought);
        _pump(token, DemoConfig.PUMP_ETH);
        uint256 followerWeth = weth.balanceOf(follower);

        _assertStatus(
            _deliverExit(_exitAs(IWingmanExecutor.ExitKind.TakeProfit, token, pool)), IWingmanExecutor.Status.Exited
        );
        uint256 back = weth.balanceOf(follower) - followerWeth;
        console2.log("demo take profit, WETH back for the copy:", back);
        assertGt(back, DemoConfig.MAX_PER_TRADE * 3 / 2, "more than +50% on the copy");
    }

    /// @dev The demo's real numbers: the leader sells everything right after our copy. The benchmark is
    ///      WingmanReactive's estimate of the pool after the leader's own sale, so the exit gets at least that.
    function test_demoNumbers_leaderExitIsFollowed() public {
        _setLimits(_demoLimits());
        (address token, address pool) = _launch(DemoConfig.POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(token, DemoConfig.LEADER_BUY)), IWingmanExecutor.Status.Bought);
        IWingmanExecutor.Exit memory exit = _leaderExitEstimate(token, pool);
        uint256 benchOut = _benchOut(exit, token);
        _leaderSellsAll(token);
        uint256 followerWeth = weth.balanceOf(follower);

        vm.expectEmit(address(executor));
        emit IWingmanExecutor.CallbackHandled(exit.eventId, exit.txHash, exit.logIndex, IWingmanExecutor.Status.Exited);
        vm.prank(address(proxy));
        uint256 gasBefore = gasleft();
        executor.onExit(reactive, exit);
        console2.log("demo exit callback gas:", gasBefore - gasleft());

        assertGe(weth.balanceOf(follower) - followerWeth, benchOut, "at least the estimate after the leader's sale");
    }

    /// @dev A leader who bought four demo-sized buys (we copy the first; the others would be Holding) dumps them at
    ///      once. Against the estimate after that sale the exit goes through; against the reserves before it (the
    ///      benchmark before this design), the leader's own dump would block it even at a 10% limit.
    function test_demoNumbers_fourTimesDumpIsFollowedAgainstTheEstimate() public {
        _setLimits(_demoLimits());
        (address token, address pool) = _launch(DemoConfig.POOL_ETH);
        _assertStatus(_deliver(_leaderBuys(token, DemoConfig.LEADER_BUY)), IWingmanExecutor.Status.Bought);
        for (uint256 i; i < 3; ++i) {
            _leaderBuys(token, DemoConfig.LEADER_BUY);
        }
        IWingmanExecutor.Exit memory estimate = _leaderExitEstimate(token, pool);
        IWingmanExecutor.Exit memory beforeSale = _exitAt(token, pool);
        uint256 snapshot = vm.snapshotState();

        _leaderSellsAll(token);
        _assertStatus(_deliverExit(estimate), IWingmanExecutor.Status.Exited);

        vm.revertToState(snapshot);
        WingmanExecutor.Limits memory limits = _demoLimits();
        limits.exitSlippageBps = 1000;
        _setLimits(limits);
        _leaderSellsAll(token);
        _assertStatus(_deliverExit(beforeSale), IWingmanExecutor.Status.ExitSlippage);
    }

    // ---------------------------------------------------------------- manual close

    function test_closePosition_onlyOwner_paysOnlyTheOwner() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        uint256 tokens = _held(token);
        (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
        uint256 expectedOut = _v2AmountOut(tokens, tokenReserve, wethReserve);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(WingmanExecutor.NotOwner.selector);
        executor.closePosition(token, 0);

        uint256 followerWeth = weth.balanceOf(follower);
        vm.expectEmit(address(executor));
        emit IWingmanExecutor.PositionClosed(token, pool, tokens, expectedOut);
        vm.prank(follower);
        executor.closePosition(token, expectedOut);
        assertEq(weth.balanceOf(follower), followerWeth + expectedOut, "the pool pays the owner");
        assertEq(IERC20(token).balanceOf(address(executor)), 0, "the whole position is sold");
        assertEq(_held(token), 0);
        assertEq(executor.openPositions(), 0);
    }

    function test_closePosition_revertsWithoutPositionOrBelowMinimum() public {
        (address token, address pool) = _launch(POOL_ETH);
        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.NothingToClose.selector);
        executor.closePosition(token, 0);

        _deliver(_leaderBuys(token, LEADER_BUY));
        uint256 tokens = _held(token);
        (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
        uint256 expectedOut = _v2AmountOut(tokens, tokenReserve, wethReserve);
        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.BelowMinWethOut.selector);
        executor.closePosition(token, expectedOut + 1);
        assertEq(_held(token), tokens, "the position stays");
    }

    function test_withdrawPosition_onlyOwner_sendsTheTokensToTheOwner() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        uint256 tokens = _held(token);
        uint256 followerWeth = weth.balanceOf(follower);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(WingmanExecutor.NotOwner.selector);
        executor.withdrawPosition(token);

        vm.expectEmit(address(executor));
        emit IWingmanExecutor.PositionClosed(token, pool, tokens, 0);
        vm.prank(follower);
        executor.withdrawPosition(token);
        assertEq(IERC20(token).balanceOf(follower), tokens, "the owner gets the whole position");
        assertEq(IERC20(token).balanceOf(address(executor)), 0);
        assertEq(weth.balanceOf(follower), followerWeth, "nothing is sold");
        assertEq(_held(token), 0);
        assertEq(executor.openPositions(), 0);

        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.NothingToClose.selector);
        executor.withdrawPosition(token);
    }

    /// A pool with no WETH left to pay (on mainnet its liquidity can be pulled): no sale can close the position, but
    /// the owner can still take the tokens and free the position's slot.
    function test_withdrawPosition_freesAPositionNoSaleCanClose() public {
        (address token, address pool) = _launch(POOL_ETH);
        _deliver(_leaderBuys(token, LEADER_BUY));
        uint256 tokens = _held(token);
        IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
        // The demo pair cannot lose its liquidity, so its reserves are mocked with the WETH side emptied.
        (uint112 reserve0, uint112 reserve1,) = IUniswapV2Pair(pool).getReserves();
        if (address(weth) < token) reserve0 = 0;
        else reserve1 = 0;
        vm.mockCall(pool, abi.encodeCall(IUniswapV2Pair.getReserves, ()), abi.encode(reserve0, reserve1, uint32(0)));

        _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.ExitSlippage);
        vm.prank(follower);
        vm.expectRevert(WingmanExecutor.BelowMinWethOut.selector);
        executor.closePosition(token, 0);

        vm.prank(follower);
        executor.withdrawPosition(token);
        assertEq(IERC20(token).balanceOf(follower), tokens);
        assertEq(executor.openPositions(), 0, "the slot is free again");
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

    /// @dev A leader exit of `token` with its own eventId, txHash and logIndex, and the pool's current reserves as the
    ///      benchmark.
    function _exitAt(address token, address pool) internal returns (IWingmanExecutor.Exit memory) {
        return _exitAs(IWingmanExecutor.ExitKind.LeaderExit, token, pool);
    }

    /// @dev An exit of `kind` with its own eventId, txHash and logIndex, and the pool's current reserves as the
    ///      benchmark (for a take profit or stop loss, as if the Sync that set it off had just landed).
    function _exitAs(IWingmanExecutor.ExitKind kind, address token, address pool)
        internal
        returns (IWingmanExecutor.Exit memory)
    {
        ++nonce;
        (uint112 reserve0, uint112 reserve1,) = IUniswapV2Pair(pool).getReserves();
        return IWingmanExecutor.Exit({
            eventId: keccak256(abi.encode("exit", nonce)),
            txHash: bytes32(nonce),
            logIndex: nonce,
            token: token,
            reserve0: reserve0,
            reserve1: reserve1,
            kind: kind
        });
    }

    /// @dev The leader exit WingmanReactive sends when the leader moves its whole balance out: the benchmark is the
    ///      pool after that sale, estimated with PoolPrice.afterSale from the reserves now.
    function _leaderExitEstimate(address token, address pool) internal returns (IWingmanExecutor.Exit memory exit) {
        exit = _exitAt(token, pool);
        bool wethIs0 = PoolPrice.wethIsToken0(address(weth), token);
        (uint256 wethReserve, uint256 tokenReserve) = PoolPrice.sides(exit.reserve0, exit.reserve1, wethIs0);
        (uint112 wethAfter, uint112 tokenAfter) =
            PoolPrice.afterSale(uint112(wethReserve), uint112(tokenReserve), IERC20(token).balanceOf(leader));
        (exit.reserve0, exit.reserve1) = PoolPrice.inPoolOrder(wethAfter, tokenAfter, wethIs0);
    }

    /// @dev What selling the whole position would bring at the exit's benchmark, as the executor computes it.
    function _benchOut(IWingmanExecutor.Exit memory exit, address token) internal view returns (uint256) {
        (uint256 wethBench, uint256 tokenBench) =
            PoolPrice.sides(exit.reserve0, exit.reserve1, PoolPrice.wethIsToken0(address(weth), token));
        return _v2AmountOut(_held(token), tokenBench, wethBench);
    }

    /// @dev Someone buys `token` for `eth`, lifting its price.
    function _pump(address token, uint256 eth) internal {
        hoax(market, eth);
        router.buy{ value: eth }(token, 0);
    }

    /// @dev Someone sells `tokens` of `token` (dealt to them), dropping its price.
    function _dump(address token, uint256 tokens) internal {
        deal(token, market, tokens);
        vm.startPrank(market);
        IERC20(token).approve(address(router), tokens);
        router.sell(token, 0);
        vm.stopPrank();
    }

    /// @dev The pool's price now, as both WingmanReactive and the executor compute it.
    function _spotNow(address pool, address token) internal view returns (uint256) {
        (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
        return PoolPrice.spot(wethReserve, tokenReserve);
    }

    /// @dev Writes the position's take-profit price (the second word of positionOf).
    function _setTakeProfitPrice(address token, uint256 price) internal {
        stdstore.target(address(executor))
            .sig(executor.positionOf.selector)
            .with_key(token)
            .depth(1)
            .checked_write(price);
    }

    /// @dev Delivers the exit the way the callback proxy does and returns the status in CallbackHandled.
    function _deliverExit(IWingmanExecutor.Exit memory exit) internal returns (IWingmanExecutor.Status) {
        vm.recordLogs();
        vm.prank(address(proxy));
        executor.onExit(reactive, exit);
        return _handledStatus(vm.getRecordedLogs());
    }

    /// @dev The leader sells every token it holds through the router.
    function _leaderSellsAll(address token) internal {
        vm.startPrank(leader);
        IERC20(token).approve(address(router), type(uint256).max);
        router.sell(token, 0);
        vm.stopPrank();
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
