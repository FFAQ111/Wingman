// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { console2 } from "forge-std/Test.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISubscriptionService } from "@reactive/src/interfaces/ISubscriptionService.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { CallbackResult, FeeMode, ReactiveTest } from "reactive-test-lib/ReactiveTest.sol";
import { OmniConstants } from "reactive-test-lib/OmniConstants.sol";
import { Config } from "../script/Config.sol";
import { WingmanReactive } from "../src/WingmanReactive.sol";
import { PoolPrice } from "../src/libraries/PoolPrice.sol";
import { IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "../src/interfaces/IWingmanExecutor.sol";
import { RecordingExecutor } from "./mocks/RecordingExecutor.sol";
import { SwapEmitter } from "./mocks/SwapEmitter.sol";
import { TransferEmitter } from "./mocks/TransferEmitter.sol";

/// @notice WingmanReactive on reactive-test-lib (omni branch), which runs the real Omni system contract and callback
///         proxy: Swaps emitted on Base Sepolia reach react() on Lasna, and the callbacks it requests reach a recording
///         stand-in for the executor. Cases test-lib cannot produce (a real txHash, malformed data) call react()
///         directly as the system contract.
contract WingmanReactiveTest is ReactiveTest {
    /// @dev Neutral amounts: on the Reactive side nothing says which of the pool's tokens is WETH.
    uint256 internal constant IN = 0.00005 ether;
    uint256 internal constant OUT = 1_000e18;
    /// @dev WingmanReactive only compares WETH's address with the token's: the lowest address makes WETH token0 of
    ///      every pool here, and the highest makes it token1.
    address internal constant WETH_FIRST = address(1);
    address internal constant WETH_LAST = address(type(uint160).max);
    /// @dev The token side of the pools in the price tests; with WETH first, _reserves(1000) is a price of 1e-9.
    uint256 internal constant TOKENS = 1e27;

    address internal follower = makeAddr("follower");
    address internal leader = makeAddr("leader");

    SwapEmitter internal pool;
    SwapEmitter internal otherPool;
    RecordingExecutor internal executor;
    TransferEmitter internal token;
    TransferEmitter internal otherToken;
    WingmanReactive internal reactive;

    function setUp() public {
        _reactiveSetUp(Config.LASNA_CHAIN_ID);
        _registerChain(Config.BASE_SEPOLIA_CHAIN_ID);

        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        pool = new SwapEmitter();
        otherPool = new SwapEmitter();
        executor = new RecordingExecutor();
        token = new TransferEmitter();
        otherToken = new TransferEmitter();
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, address(pool));
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, address(otherPool));
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, address(executor));
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, address(token));
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, address(otherToken));

        _switchToChain(Config.LASNA_CHAIN_ID);
        reactive = _deployReactive(leader, WETH_FIRST);
        vm.prank(follower);
        reactive.setExecutor(address(executor));
    }

    // ---------------------------------------------------------------- subscription and callback

    function test_constructor_subscribesToLeaderSwapsOnAnyPool() public {
        vm.expectCall(
            Config.SYSTEM_CONTRACT,
            abi.encodeCall(
                ISubscriptionService.subscribe,
                (
                    Config.BASE_SEPOLIA_CHAIN_ID,
                    address(0), // any pool
                    uint256(IUniswapV2Pair.Swap.selector),
                    OmniConstants.REACTIVE_IGNORE,
                    uint256(uint160(leader)), // the Swap's recipient
                    OmniConstants.REACTIVE_IGNORE
                )
            )
        );
        new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, leader, WETH_FIRST);
    }

    function test_constructor_refusesZeroLeader() public {
        vm.expectRevert(WingmanReactive.ZeroAddress.selector);
        new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, address(0), WETH_FIRST);
    }

    /// Without WETH's address the pool's price cannot be told from its inverse.
    function test_constructor_refusesZeroWeth() public {
        vm.expectRevert(WingmanReactive.ZeroAddress.selector);
        new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, leader, address(0));
    }

    function test_leaderBuy_requestsCallbackToExecutor() public {
        _swap(pool, IN, 0, 0, OUT, leader);
        CallbackResult[] memory r = _react(FeeMode.Subsidized);

        assertEq(r.length, 1, "one callback");
        assertEq(r[0].destChainId, Config.BASE_SEPOLIA_CHAIN_ID);
        assertEq(r[0].recipient, address(executor));
        assertEq(r[0].gasLimit, 1_000_000);
        assertTrue(r[0].success, "the executor accepted it");
        assertEq(executor.calls(), 1);
        assertEq(executor.lastSender(), address(reactive), "the network fills in WingmanReactive's address");
        // test-lib's LogRecord has txHash, logIndex and blockHash 0 and the current block number.
        IWingmanExecutor.LeaderSwap memory expected = IWingmanExecutor.LeaderSwap({
            eventId: keccak256(abi.encode(_record(address(pool), IN, 0, 0, OUT, leader))),
            txHash: bytes32(0),
            logIndex: 0,
            pool: address(pool),
            leader: leader,
            amount0In: IN,
            amount1In: 0,
            amount0Out: 0,
            amount1Out: OUT
        });
        assertEq(abi.encode(executor.lastSwap()), abi.encode(expected), "delivered swap");
    }

    function test_leaderBuysOnAnyPool_inEitherDirection() public {
        _swap(pool, IN, 0, 0, OUT, leader); // token0 in, token1 out
        _swap(otherPool, 0, IN, OUT, 0, leader); // token1 in, token0 out, on another pool
        CallbackResult[] memory r = _react(FeeMode.Subsidized);
        assertEq(r.length, 2);
        assertEq(executor.calls(), 2);
        assertEq(executor.lastSwap().pool, address(otherPool));
        assertEq(executor.lastSwap().amount1In, IN);
    }

    function test_swapPayingSomeoneElse_isIgnored() public {
        _swap(pool, IN, 0, 0, OUT, makeAddr("someone else"));
        CallbackResult[] memory r = _react(FeeMode.Subsidized);
        assertEq(r.length, 0);
        assertEq(_callbackRequests(), 0);
    }

    // ---------------------------------------------------------------- what cannot be a leader buy

    /// Each pair breaks one condition of a buy, once with token0 paid in and once with token1, so dropping any single
    /// condition from either direction lets one of them through.
    function test_swapsThatCannotBeBuys_areIgnored() public {
        _swap(pool, 0, 0, 0, 0, leader); // nothing moved
        _swap(pool, IN, 0, IN, 0, leader); // in and out on the same side
        _swap(pool, 0, 0, 0, OUT, leader); // nothing paid in
        _swap(pool, 0, 0, OUT, 0, leader);
        _swap(pool, IN, 0, 0, 0, leader); // nothing paid out
        _swap(pool, 0, IN, 0, 0, leader);
        _swap(pool, IN, IN, 0, OUT, leader); // both sides paid in
        _swap(pool, IN, IN, OUT, 0, leader);
        _swap(pool, IN, 0, OUT, OUT, leader); // both sides paid out
        _swap(pool, 0, IN, OUT, OUT, leader);
        _swap(pool, 0, IN, OUT, 0, leader); // the one real buy, which shows react() ran for the batch
        _react(FeeMode.Subsidized);
        assertEq(_callbackRequests(), 1, "only the real buy");
        assertEq(executor.lastSwap().amount1In, IN, "and it is that buy");
    }

    /// test-lib silently drops callbacks to unregistered recipients such as address(0), so this counts requests.
    function test_noExecutorYet_requestsNothing() public {
        address otherLeader = makeAddr("other leader");
        WingmanReactive fresh = _deployReactive(otherLeader, WETH_FIRST);
        _swap(pool, IN, 0, 0, OUT, otherLeader);
        _react(FeeMode.Subsidized);
        assertEq(_callbackRequests(), 0, "no request before the executor is set");

        vm.prank(follower);
        fresh.setExecutor(address(executor));
        _swap(pool, IN, 0, 0, OUT, otherLeader);
        _react(FeeMode.Subsidized);
        assertEq(_callbackRequests(), 1, "the same swap is followed once it is set");
    }

    // ---------------------------------------------------------------- react() called directly

    function test_react_onlyFromSystemContract() public {
        IReactive.LogRecord memory log = _record(address(pool), IN, 0, 0, OUT, leader);
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, stranger, Config.SYSTEM_CONTRACT));
        reactive.react(log);
    }

    /// Anyone can emit a log with Swap's topic0 and the leader as topic2, whatever the data; react() returns.
    function test_react_ignoresOtherEventsAndMalformedSwaps() public {
        IReactive.LogRecord memory sync = _record(address(pool), IN, 0, 0, OUT, leader);
        sync.topic0 = uint256(IUniswapV2Pair.Sync.selector); // a buy's data under another event
        IReactive.LogRecord memory noData = _record(address(pool), IN, 0, 0, OUT, leader);
        noData.data = "";
        IReactive.LogRecord memory threeWords = _record(address(pool), IN, 0, 0, OUT, leader);
        threeWords.data = new bytes(96);

        vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
        vm.startPrank(Config.SYSTEM_CONTRACT);
        reactive.react(sync);
        reactive.react(noData);
        reactive.react(threeWords);
        vm.stopPrank();
    }

    /// On-chain LogRecords carry the origin txHash and logIndex, but test-lib always passes 0, so this test calls
    /// react() directly with real-looking values.
    function test_react_copiesOriginTxHashAndLogIndex() public {
        IReactive.LogRecord memory log = _record(address(pool), IN, 0, 0, OUT, leader);
        log.txHash = uint256(keccak256("origin tx"));
        log.logIndex = 7;
        log.blockHash = uint256(keccak256("origin block"));
        IWingmanExecutor.LeaderSwap memory expected = IWingmanExecutor.LeaderSwap({
            eventId: keccak256(abi.encode(log)),
            txHash: keccak256("origin tx"),
            logIndex: 7,
            pool: address(pool),
            leader: leader,
            amount0In: IN,
            amount1In: 0,
            amount0Out: 0,
            amount1Out: OUT
        });
        vm.expectCall(
            Config.SYSTEM_CONTRACT,
            abi.encodeCall(
                ISystemContract.requestCallbackV_1_0,
                (ISystemContract.CallbackConfiguration_V_1_0({
                        chainId: Config.BASE_SEPOLIA_CHAIN_ID,
                        recipient: address(executor),
                        gasLimit: 1_000_000,
                        payload: abi.encodeCall(IWingmanExecutor.onLeaderSwap, (address(0), expected))
                    }))
            )
        );
        vm.prank(Config.SYSTEM_CONTRACT);
        reactive.react(log);
    }

    /// Each path that does work: the copy-buy request, tracking a new position (with its Sync subscription), and the
    /// exit request.
    function test_react_gasStaysFarBelowTheCap() public {
        uint256 copyBuy = _reactGas(_record(address(pool), IN, 0, 0, OUT, leader));
        uint256 opened = _reactGas(
            _positionRecord(
                IWingmanExecutor.PositionOpened.selector, address(token), address(pool), _openedData(5e17, 9e26)
            )
        );
        uint256 exit = _reactGas(_transferRecord(address(token), leader, makeAddr("buyer"), abi.encode(uint256(1))));
        _open(address(otherToken), address(otherPool), 5e17, 9e26, PoolPrice.spot(6e17, 9e26), 0);
        uint256 takeProfit = _reactGas(_syncRecord(address(otherPool), 6e17, 9e26));
        console2.log("react() gas, copy-buy request:", copyBuy);
        console2.log("react() gas, PositionOpened:", opened);
        console2.log("react() gas, exit request:", exit);
        console2.log("react() gas, take-profit request:", takeProfit);
        assertLt(copyBuy, 300_000, "react() gets at most 900,000 gas");
        assertLt(opened, 300_000);
        assertLt(exit, 300_000);
        assertLt(takeProfit, 300_000);
    }

    // ---------------------------------------------------------------- following the leader out

    function test_constructor_subscribesToLeaderTransfersOfAnyToken() public {
        vm.expectCall(
            Config.SYSTEM_CONTRACT,
            abi.encodeCall(
                ISubscriptionService.subscribe,
                (
                    Config.BASE_SEPOLIA_CHAIN_ID,
                    address(0), // any token
                    uint256(IERC20.Transfer.selector),
                    uint256(uint160(leader)), // the sender
                    OmniConstants.REACTIVE_IGNORE,
                    OmniConstants.REACTIVE_IGNORE
                )
            )
        );
        new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, leader, WETH_FIRST);
    }

    function test_setExecutor_subscribesToTheExecutorsPositionEvents() public {
        WingmanReactive fresh = _deployReactive(makeAddr("other leader"), WETH_FIRST);
        vm.expectCall(
            Config.SYSTEM_CONTRACT,
            abi.encodeCall(
                ISubscriptionService.subscribe,
                (
                    Config.BASE_SEPOLIA_CHAIN_ID,
                    address(executor),
                    uint256(IWingmanExecutor.PositionOpened.selector),
                    OmniConstants.REACTIVE_IGNORE,
                    OmniConstants.REACTIVE_IGNORE,
                    OmniConstants.REACTIVE_IGNORE
                )
            )
        );
        vm.expectCall(
            Config.SYSTEM_CONTRACT,
            abi.encodeCall(
                ISubscriptionService.subscribe,
                (
                    Config.BASE_SEPOLIA_CHAIN_ID,
                    address(executor),
                    uint256(IWingmanExecutor.PositionClosed.selector),
                    OmniConstants.REACTIVE_IGNORE,
                    OmniConstants.REACTIVE_IGNORE,
                    OmniConstants.REACTIVE_IGNORE
                )
            )
        );
        vm.prank(follower);
        fresh.setExecutor(address(executor));
    }

    function test_positionOpened_tracksThePoolAndSubscribesToItsSync() public {
        vm.expectCall(
            Config.SYSTEM_CONTRACT, _syncSubscriptionCall(ISubscriptionService.subscribe.selector, address(pool))
        );
        _open(address(token), address(pool), 5e17, 9e26);
        assertEq(reactive.poolOf(address(token)), address(pool));
        (uint112 reserve0, uint112 reserve1) = reactive.reservesOf(address(pool));
        assertEq(reserve0, 5e17);
        assertEq(reserve1, 9e26);
    }

    function test_leaderTransferOfHeldToken_requestsExitWithRecordedReserves() public {
        _emitPositionOpened(address(token), address(pool), 5e17, 9e26);
        _react(FeeMode.Subsidized); // WingmanReactive starts tracking the pool
        address buyer = makeAddr("buyer");
        _emitTransfer(token, leader, buyer, 1);
        CallbackResult[] memory r = _react(FeeMode.Subsidized);

        assertEq(r.length, 1, "one callback");
        assertEq(r[0].destChainId, Config.BASE_SEPOLIA_CHAIN_ID);
        assertEq(r[0].recipient, address(executor));
        assertEq(r[0].gasLimit, 1_000_000);
        assertTrue(r[0].success, "the executor accepted it");
        assertEq(executor.exitCalls(), 1);
        assertEq(executor.lastSender(), address(reactive), "the network fills in WingmanReactive's address");
        IWingmanExecutor.Exit memory expected = IWingmanExecutor.Exit({
            eventId: keccak256(abi.encode(_transferRecord(address(token), leader, buyer, abi.encode(uint256(1))))),
            txHash: bytes32(0),
            logIndex: 0,
            token: address(token),
            reserve0: 5e17,
            reserve1: 9e26,
            kind: IWingmanExecutor.ExitKind.LeaderExit
        });
        assertEq(abi.encode(executor.lastExit()), abi.encode(expected), "delivered exit");
    }

    function test_syncAfterPositionOpened_updatesTheExitBenchmark() public {
        _emitPositionOpened(address(token), address(pool), 5e17, 9e26);
        _react(FeeMode.Subsidized); // tracks the pool; the Sync subscription takes effect when this cycle ends
        _emitSync(pool, 6e17, 8e26);
        _react(FeeMode.Subsidized);
        (uint112 reserve0, uint112 reserve1) = reactive.reservesOf(address(pool));
        assertEq(reserve0, 6e17);
        assertEq(reserve1, 8e26);

        _emitTransfer(token, leader, makeAddr("buyer"), 1);
        _react(FeeMode.Subsidized);
        assertEq(executor.exitCalls(), 1);
        assertEq(executor.lastExit().reserve0, 6e17, "the exit carries the latest Sync");
        assertEq(executor.lastExit().reserve1, 8e26);
    }

    function test_leaderTransferOfTokenNotHeld_requestsNothing() public {
        _emitPositionOpened(address(token), address(pool), 5e17, 9e26);
        _react(FeeMode.Subsidized);
        _emitTransfer(otherToken, leader, makeAddr("buyer"), 1);
        _react(FeeMode.Subsidized);
        assertEq(_callbackRequests(), 0);
    }

    /// Anyone can make a token emit a Transfer from the leader that moves nothing: most ERC-20s let
    /// transferFrom(leader, anyone, 0) through without an allowance (address poisoning uses it).
    function test_transferThatMovesNothing_requestsNothing() public {
        _open(address(token), address(pool), 5e17, 9e26);
        assertEq(reactive.poolOf(address(token)), address(pool), "held, so only the transfer itself can stop it");
        IReactive.LogRecord memory zero =
            _transferRecord(address(token), leader, makeAddr("poisoner"), abi.encode(uint256(0)));
        IReactive.LogRecord memory nft = _transferRecord(address(token), leader, makeAddr("buyer"), ""); // ERC-721
        nft.topic3 = 7; // the token id is indexed, so there is no data
        nft.opCode = 4;
        IReactive.LogRecord memory twoWords =
            _transferRecord(address(token), leader, makeAddr("buyer"), abi.encode(uint256(1), uint256(2)));

        vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
        vm.startPrank(Config.SYSTEM_CONTRACT);
        reactive.react(zero);
        reactive.react(nft);
        reactive.react(twoWords);
        vm.stopPrank();
    }

    function test_positionClosed_unsubscribesWithTheSameArguments() public {
        _open(address(token), address(pool), 5e17, 9e26);
        vm.expectCall(
            Config.SYSTEM_CONTRACT, _syncSubscriptionCall(ISubscriptionService.unsubscribe.selector, address(pool))
        );
        _close(address(token), address(pool));
        assertEq(reactive.poolOf(address(token)), address(0));
        (uint112 reserve0,) = reactive.reservesOf(address(pool));
        assertEq(reserve0, 0);

        // Logs the network delivers before the unsubscription takes effect change nothing.
        vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
        vm.startPrank(Config.SYSTEM_CONTRACT);
        reactive.react(_syncRecord(address(pool), 6e17, 8e26));
        reactive.react(_transferRecord(address(token), leader, makeAddr("buyer"), abi.encode(uint256(1))));
        vm.stopPrank();
        (reserve0,) = reactive.reservesOf(address(pool));
        assertEq(reserve0, 0, "a late Sync does not track the pool again");
    }

    function test_reopenedPosition_isTrackedAgain() public {
        _open(address(token), address(pool), 5e17, 9e26);
        _close(address(token), address(pool));
        vm.expectCall(
            Config.SYSTEM_CONTRACT, _syncSubscriptionCall(ISubscriptionService.subscribe.selector, address(pool))
        );
        _open(address(token), address(pool), 6e17, 8e26);
        assertEq(reactive.poolOf(address(token)), address(pool));
        (uint112 reserve0, uint112 reserve1) = reactive.reservesOf(address(pool));
        assertEq(reserve0, 6e17);
        assertEq(reserve1, 8e26);
    }

    // ---------------------------------------------------------------- take profit and stop loss

    function test_positionOpened_recordsTheExitPrices() public {
        _open(address(token), address(pool), 5e17, 9e26, 123, 45);
        WingmanReactive.Tracked memory tracked = _tracked(address(pool));
        assertEq(tracked.token, address(token));
        assertEq(tracked.takeProfitPrice, 123);
        assertEq(tracked.stopLossPrice, 45);
        assertEq(tracked.takeProfitAt, 0, "nothing requested yet");
        assertEq(tracked.stopLossAt, 0);
    }

    /// A price exactly at the line has reached it, as on the executor's side (PoolPrice.atOrAbove). The exit carries
    /// the Sync that set it off as its benchmark.
    function test_syncAtTheTakeProfitLine_requestsTakeProfitWithThatSync() public {
        _openAt(1000, _line(1500), _line(700));
        _syncAt(1499);
        assertEq(executor.exitCalls(), 0, "just under the line");
        IReactive.LogRecord memory log = _syncAt(1500);
        assertEq(executor.exitCalls(), 1, "at the line");
        _assertLastExit(log, 1500, IWingmanExecutor.ExitKind.TakeProfit);
    }

    /// The stop loss's floor starts from the price before the line was crossed, not from the Sync that crossed it.
    function test_syncAtTheStopLossLine_requestsStopLossFromThePriceBefore() public {
        _openAt(1000, _line(1500), _line(700));
        _syncAt(720);
        assertEq(executor.exitCalls(), 0, "above the line");
        IReactive.LogRecord memory log = _syncAt(700);
        assertEq(executor.exitCalls(), 1, "at the line");
        _assertLastExit(log, 720, IWingmanExecutor.ExitKind.StopLoss);
    }

    /// One request per cooldown: the next Syncs over the line wait until COOLDOWN has passed since the request.
    function test_takeProfit_waitsOutItsCooldown() public {
        _openAt(1000, _line(1500), _line(700));
        uint256 start = block.timestamp;
        _syncAt(1600);
        assertEq(executor.exitCalls(), 1);
        vm.warp(start + 19);
        _syncAt(1610);
        assertEq(executor.exitCalls(), 1, "still cooling down");
        vm.warp(start + 20);
        IReactive.LogRecord memory log = _syncAt(1620);
        assertEq(executor.exitCalls(), 2, "cooled down");
        _assertLastExit(log, 1620, IWingmanExecutor.ExitKind.TakeProfit);
    }

    /// A take profit that came to nothing (the pump faded) must not hold back the stop loss of a crash after it.
    function test_stopLoss_hasItsOwnCooldown() public {
        _openAt(1000, _line(1500), _line(700));
        uint256 start = block.timestamp;
        _syncAt(1600);
        vm.warp(start + 5);
        IReactive.LogRecord memory log = _syncAt(500);
        assertEq(executor.exitCalls(), 2, "the stop loss is requested during the take profit's cooldown");
        _assertLastExit(log, 1600, IWingmanExecutor.ExitKind.StopLoss);
    }

    /// With WETH as token1 the pool reports (token, WETH). Read the wrong way round, 1.4e18 WETH against 1e27 tokens
    /// is an enormous price and would set the take profit off.
    function test_takeProfit_withWethAsToken1() public {
        WingmanReactive wethLast = _deployReactive(leader, WETH_LAST);
        vm.prank(follower);
        wethLast.setExecutor(address(executor));
        vm.prank(Config.SYSTEM_CONTRACT);
        wethLast.react(
            _positionRecord(
                IWingmanExecutor.PositionOpened.selector,
                address(token),
                address(pool),
                _openedData(uint112(TOKENS), 1e18, PoolPrice.spot(1.5e18, TOKENS), 0)
            )
        );
        _react(FeeMode.Subsidized); // the Sync subscription takes effect

        _emitSync(pool, uint112(TOKENS), 1.4e18);
        _react(FeeMode.Subsidized);
        assertEq(executor.exitCalls(), 0, "under the line");
        _emitSync(pool, uint112(TOKENS), 1.5e18);
        _react(FeeMode.Subsidized);
        assertEq(executor.exitCalls(), 1, "at the line");
        IWingmanExecutor.Exit memory exit = executor.lastExit();
        assertEq(uint256(exit.kind), uint256(IWingmanExecutor.ExitKind.TakeProfit));
        assertEq(exit.reserve0, TOKENS, "the benchmark in the pool's order");
        assertEq(exit.reserve1, 1.5e18);
    }

    /// A Sync the network delivers before the unsubscription takes effect finds no tracked position, even at the
    /// take-profit line the position had.
    function test_positionClosed_lateSyncRequestsNothing() public {
        _open(address(token), address(pool), 5e17, 9e26, PoolPrice.spot(6e17, 8e26), 0);
        _close(address(token), address(pool));
        assertEq(_tracked(address(pool)).token, address(0), "no longer tracked");

        vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
        vm.prank(Config.SYSTEM_CONTRACT);
        reactive.react(_syncRecord(address(pool), 6e17, 8e26));
    }

    /// A real V2 pool never empties a side, but a Sync that did must not revert react() or price anything: with
    /// lines every computed price would reach, nothing is requested.
    function test_syncWithAZeroReserve_doesNotRevert() public {
        _open(address(token), address(pool), 5e17, 9e26, 0, type(uint256).max);
        vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
        vm.startPrank(Config.SYSTEM_CONTRACT);
        reactive.react(_syncRecord(address(pool), 0, 9e26));
        reactive.react(_syncRecord(address(pool), 5e17, 0));
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- owner

    function test_setExecutor_onlyOwner_nonZero_onlyOnce() public {
        WingmanReactive fresh = _deployReactive(makeAddr("other leader"), WETH_FIRST);
        address stranger = makeAddr("stranger");
        address another = makeAddr("another executor");

        vm.prank(stranger);
        vm.expectRevert(WingmanReactive.NotOwner.selector);
        fresh.setExecutor(address(executor));

        vm.prank(follower);
        vm.expectRevert(WingmanReactive.ZeroAddress.selector);
        fresh.setExecutor(address(0));

        vm.expectEmit(address(fresh));
        emit WingmanReactive.ExecutorSet(address(executor));
        vm.prank(follower);
        fresh.setExecutor(address(executor));
        assertEq(fresh.executor(), address(executor));

        vm.prank(follower);
        vm.expectRevert(WingmanReactive.ExecutorAlreadySet.selector);
        fresh.setExecutor(another);
    }

    // ---------------------------------------------------------------- fees

    function test_withdraw_onlyOwner_onlyToOwner() public {
        hoax(follower, 1 ether);
        WingmanReactive funded = new WingmanReactive{ value: 1 ether }(Config.BASE_SEPOLIA_CHAIN_ID, leader, WETH_FIRST);
        assertEq(address(funded).balance, 1 ether, "funded at deployment");
        address stranger = makeAddr("stranger");

        vm.prank(stranger);
        vm.expectRevert(WingmanReactive.NotOwner.selector);
        funded.withdraw(1 ether);

        vm.prank(follower);
        funded.withdraw(0.4 ether);
        assertEq(follower.balance, 0.4 ether, "paid to the owner");
        assertEq(address(funded).balance, 0.6 ether);
    }

    /// Out of lREACT, WingmanReactive owes its react() fee and the network pauses its subscription. Once it holds
    /// lREACT again, anyone can cover the debt and reacting resumes.
    function test_coverDebt_clearsDebtAndReactingResumes() public {
        IPayable system = IPayable(payable(Config.SYSTEM_CONTRACT));
        vm.txGasPrice(1 gwei);
        _swap(pool, IN, 0, 0, OUT, leader);
        _react(FeeMode.Metered); // reactive holds no lREACT
        uint256 owed = system.debt(address(reactive));
        assertGt(owed, 0, "the react() fee became debt");

        _swap(pool, IN, 0, 0, OUT, leader);
        _react(FeeMode.Subsidized);
        assertEq(_callbackRequests(), 0, "paused while in debt");

        vm.deal(address(reactive), 1 ether);
        vm.prank(makeAddr("anyone"));
        reactive.coverDebt();
        assertEq(system.debt(address(reactive)), 0, "debt covered");
        assertEq(address(reactive).balance, 1 ether - owed, "paid from its own balance");

        _swap(pool, IN, 0, 0, OUT, leader);
        _react(FeeMode.Subsidized);
        assertEq(_callbackRequests(), 1, "reacting resumes");
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Deployed by the follower and registered on Lasna: test-lib ignores the subscriptions of a reactive
    ///      contract it does not know.
    function _deployReactive(address leader_, address weth_) internal returns (WingmanReactive deployed) {
        vm.prank(follower);
        deployed = new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, leader_, weth_);
        _registerContract(Config.LASNA_CHAIN_ID, address(deployed));
    }

    function _swap(
        SwapEmitter pool_,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address to
    ) internal {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        pool_.emitSwap(amount0In, amount1In, amount0Out, amount1Out, to);
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    /// @dev The executor stand-in emits PositionOpened on Base Sepolia.
    function _emitPositionOpened(address token_, address pool_, uint112 reserve0, uint112 reserve1) internal {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        executor.emitPositionOpened(token_, pool_, reserve0, reserve1);
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    function _emitSync(SwapEmitter pool_, uint112 reserve0, uint112 reserve1) internal {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        pool_.emitSync(reserve0, reserve1);
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    function _emitTransfer(TransferEmitter token_, address from, address to, uint256 value) internal {
        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        token_.emitTransfer(from, to, value);
        _switchToChain(Config.LASNA_CHAIN_ID);
    }

    /// @dev Gas of one react() call made the way the system contract makes it.
    function _reactGas(IReactive.LogRecord memory log) internal returns (uint256 used) {
        vm.prank(Config.SYSTEM_CONTRACT);
        uint256 gasBefore = gasleft();
        reactive.react(log);
        used = gasBefore - gasleft();
    }

    /// @dev A Transfer LogRecord as test-lib builds it (see _record): sender in topic1, recipient in topic2.
    function _transferRecord(address token_, address from, address to, bytes memory data)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chainId: Config.BASE_SEPOLIA_CHAIN_ID,
            contractAddress: token_,
            topic0: uint256(IERC20.Transfer.selector),
            topic1: uint256(uint160(from)),
            topic2: uint256(uint160(to)),
            topic3: 0,
            data: data,
            blockNumber: block.number,
            opCode: 3,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _syncRecord(address pool_, uint112 reserve0, uint112 reserve1)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chainId: Config.BASE_SEPOLIA_CHAIN_ID,
            contractAddress: pool_,
            topic0: uint256(IUniswapV2Pair.Sync.selector),
            topic1: 0,
            topic2: 0,
            topic3: 0,
            data: abi.encode(reserve0, reserve1),
            blockNumber: block.number,
            opCode: 1,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    /// @dev A PositionOpened or PositionClosed LogRecord from the executor: token in topic1, pool in topic2.
    function _positionRecord(bytes32 topic0, address token_, address pool_, bytes memory data)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chainId: Config.BASE_SEPOLIA_CHAIN_ID,
            contractAddress: address(executor),
            topic0: uint256(topic0),
            topic1: uint256(uint160(token_)),
            topic2: uint256(uint160(pool_)),
            topic3: 0,
            data: data,
            blockNumber: block.number,
            opCode: 3,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    /// @dev PositionOpened's data with the pool's reserves after the buy and exit prices no pool price reaches.
    function _openedData(uint112 reserve0, uint112 reserve1) internal pure returns (bytes memory) {
        return _openedData(reserve0, reserve1, type(uint256).max, 0);
    }

    /// @dev PositionOpened's data with these exit prices; WingmanReactive does not read the amounts.
    function _openedData(uint112 reserve0, uint112 reserve1, uint256 takeProfitPrice, uint256 stopLossPrice)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(uint256(0), uint256(0), reserve0, reserve1, takeProfitPrice, stopLossPrice);
    }

    /// @dev WingmanReactive handles the executor's PositionOpened, delivered directly as the system contract.
    function _open(address token_, address pool_, uint112 reserve0, uint112 reserve1) internal {
        _open(token_, pool_, reserve0, reserve1, type(uint256).max, 0);
    }

    function _open(
        address token_,
        address pool_,
        uint112 reserve0,
        uint112 reserve1,
        uint256 takeProfitPrice,
        uint256 stopLossPrice
    ) internal {
        vm.prank(Config.SYSTEM_CONTRACT);
        reactive.react(
            _positionRecord(
                IWingmanExecutor.PositionOpened.selector,
                token_,
                pool_,
                _openedData(reserve0, reserve1, takeProfitPrice, stopLossPrice)
            )
        );
    }

    // ---------------------------------------------------------------- price-test helpers

    /// @dev Reserves for a price of `milli` thousandths of 1e-9 WETH per token unit (1000 is 1e-9), WETH as token0.
    function _reserves(uint256 milli) internal pure returns (uint112, uint112) {
        return (uint112(milli * 1e15), uint112(TOKENS));
    }

    /// @dev The price of _reserves(milli), as a take-profit or stop-loss line.
    function _line(uint256 milli) internal pure returns (uint256) {
        return PoolPrice.spot(milli * 1e15, TOKENS);
    }

    /// @dev Opens the position in `token` on `pool` at _reserves(milli) with these exit prices, and lets the Sync
    ///      subscription take effect.
    function _openAt(uint256 milli, uint256 takeProfitPrice, uint256 stopLossPrice) internal {
        (uint112 reserve0, uint112 reserve1) = _reserves(milli);
        _open(address(token), address(pool), reserve0, reserve1, takeProfitPrice, stopLossPrice);
        _react(FeeMode.Subsidized);
    }

    /// @dev `pool` trades to _reserves(milli): its Sync reaches WingmanReactive, and any callback it asks for is
    ///      delivered. Returns the LogRecord test-lib built for that Sync (its hash is the eventId).
    function _syncAt(uint256 milli) internal returns (IReactive.LogRecord memory) {
        (uint112 reserve0, uint112 reserve1) = _reserves(milli);
        _emitSync(pool, reserve0, reserve1);
        _react(FeeMode.Subsidized);
        return _syncRecord(address(pool), reserve0, reserve1);
    }

    /// @dev The last exit delivered was `kind`, set off by `log`, for `token`, with _reserves(benchMilli) as its
    ///      benchmark.
    function _assertLastExit(IReactive.LogRecord memory log, uint256 benchMilli, IWingmanExecutor.ExitKind kind)
        internal
        view
    {
        IWingmanExecutor.Exit memory exit = executor.lastExit();
        (uint112 reserve0, uint112 reserve1) = _reserves(benchMilli);
        assertEq(exit.eventId, keccak256(abi.encode(log)), "eventId: the LogRecord that set it off");
        assertEq(exit.token, address(token));
        assertEq(exit.reserve0, reserve0, "benchmark, WETH side");
        assertEq(exit.reserve1, reserve1, "benchmark, token side");
        assertEq(uint256(exit.kind), uint256(kind), "kind");
    }

    /// @dev WingmanReactive's state for `pool_`.
    function _tracked(address pool_) internal view returns (WingmanReactive.Tracked memory tracked) {
        (tracked.token, tracked.takeProfitAt, tracked.stopLossAt, tracked.takeProfitPrice, tracked.stopLossPrice) =
            reactive.trackedOf(pool_);
    }

    function _close(address token_, address pool_) internal {
        vm.prank(Config.SYSTEM_CONTRACT);
        reactive.react(
            _positionRecord(IWingmanExecutor.PositionClosed.selector, token_, pool_, abi.encode(uint256(0), uint256(0)))
        );
    }

    /// @dev The call that subscribes to `pool_`'s Sync, or with unsubscribe's selector stops it. Both must take
    ///      exactly these arguments, or the unsubscription matches nothing and the pool keeps costing lREACT.
    function _syncSubscriptionCall(bytes4 selector, address pool_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(
            selector,
            Config.BASE_SEPOLIA_CHAIN_ID,
            pool_,
            uint256(IUniswapV2Pair.Sync.selector),
            OmniConstants.REACTIVE_IGNORE,
            OmniConstants.REACTIVE_IGNORE,
            OmniConstants.REACTIVE_IGNORE
        );
    }

    /// @dev The LogRecord test-lib builds for that Swap (ReactEngine._toLogRecord): the SwapEmitter's caller is the
    ///      Swap's sender, the opCode is the topic count, and the block hash, txHash and logIndex are 0.
    function _record(
        address pool_,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address to
    ) internal view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: Config.BASE_SEPOLIA_CHAIN_ID,
            contractAddress: pool_,
            topic0: uint256(IUniswapV2Pair.Swap.selector),
            topic1: uint256(uint160(address(this))),
            topic2: uint256(uint160(to)),
            topic3: 0,
            data: abi.encode(amount0In, amount1In, amount0Out, amount1Out),
            blockNumber: block.number,
            opCode: 3,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    /// @dev Callbacks requested in the last _react. test-lib silently drops a callback to an unregistered
    ///      recipient such as address(0), so "nothing requested" is checked here rather than in _react's results.
    function _callbackRequests() internal view returns (uint256) {
        return _countEmitted(Config.SYSTEM_CONTRACT, OmniConstants.TOPIC_CALLBACK_REQUEST);
    }
}
