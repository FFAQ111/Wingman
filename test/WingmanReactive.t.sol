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
        _close(address(otherToken), address(otherPool));
        _open(address(otherToken), address(otherPool), 5e17, 9e26);
        _reactGas(_transferRecord(address(otherToken), leader, address(otherPool), abi.encode(uint256(1e25))));
        vm.warp(vm.getBlockTimestamp() + reactive.COOLDOWN());
        uint256 retry = _reactGas(_syncRecord(address(otherPool), 5e17, 9e26));
        console2.log("react() gas, copy-buy request:", copyBuy);
        console2.log("react() gas, PositionOpened:", opened);
        console2.log("react() gas, exit request:", exit);
        console2.log("react() gas, take-profit request:", takeProfit);
        console2.log("react() gas, leader-exit retry:", retry);
        assertLt(copyBuy, 300_000, "react() gets at most 900,000 gas");
        assertLt(opened, 300_000);
        assertLt(exit, 300_000);
        assertLt(takeProfit, 300_000);
        assertLt(retry, 300_000);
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

    /// The leader sells 1e26 tokens into a pool recorded at 5e17 WETH and 9e26 tokens. The exit's benchmark is the
    /// pool after that sale without the fee: 1e27 tokens and 5e17 * 9e26 / 1e27 = 4.5e17 WETH.
    function test_leaderTransfer_requestsExitAgainstTheSaleEstimate() public {
        _emitPositionOpened(address(token), address(pool), 5e17, 9e26);
        _react(FeeMode.Subsidized); // WingmanReactive starts tracking the pool
        _emitTransfer(token, leader, address(pool), 1e26);
        CallbackResult[] memory r = _react(FeeMode.Subsidized);

        assertEq(r.length, 1, "one callback");
        assertEq(r[0].destChainId, Config.BASE_SEPOLIA_CHAIN_ID);
        assertEq(r[0].recipient, address(executor));
        assertEq(r[0].gasLimit, 1_000_000);
        assertTrue(r[0].success, "the executor accepted it");
        assertEq(executor.exitCalls(), 1);
        assertEq(executor.lastSender(), address(reactive), "the network fills in WingmanReactive's address");
        IWingmanExecutor.Exit memory expected = IWingmanExecutor.Exit({
            eventId: keccak256(
                abi.encode(_transferRecord(address(token), leader, address(pool), abi.encode(uint256(1e26))))
            ),
            txHash: bytes32(0),
            logIndex: 0,
            token: address(token),
            reserve0: 45e16,
            reserve1: 1e27,
            kind: IWingmanExecutor.ExitKind.LeaderExit
        });
        assertEq(abi.encode(executor.lastExit()), abi.encode(expected), "delivered exit");
    }

    /// The estimate starts from the latest Sync: 6e17 WETH and 8e26 tokens, then 2e26 sold, is 4.8e17 and 1e27.
    function test_syncAfterPositionOpened_updatesTheExitBenchmark() public {
        _emitPositionOpened(address(token), address(pool), 5e17, 9e26);
        _react(FeeMode.Subsidized); // tracks the pool; the Sync subscription takes effect when this cycle ends
        _emitSync(pool, 6e17, 8e26);
        _react(FeeMode.Subsidized);
        (uint112 reserve0, uint112 reserve1) = reactive.reservesOf(address(pool));
        assertEq(reserve0, 6e17);
        assertEq(reserve1, 8e26);

        _emitTransfer(token, leader, makeAddr("buyer"), 2e26);
        _react(FeeMode.Subsidized);
        assertEq(executor.exitCalls(), 1);
        assertEq(executor.lastExit().reserve0, 48e16, "estimated from the latest Sync");
        assertEq(executor.lastExit().reserve1, 1e27);
    }

    /// Opened at 1e18 WETH and 1e27 tokens, the leader moves 1e26 out: E is 1e18 * 1e27 / 1.1e27 WETH (rounded down)
    /// against 1.1e27 tokens, a price of about 0.83 of the opening one. A blocked leader exit is retried once a Sync
    /// after the cooldown shows the price back at E, with E itself as the benchmark again.
    function test_blockedLeaderExit_retriesOnceThePriceIsBackAtTheEstimate() public {
        _openAt(1000, type(uint256).max, 0);
        uint256 start = vm.getBlockTimestamp();
        _emitTransfer(token, leader, address(pool), 1e26);
        _react(FeeMode.Subsidized);
        assertEq(executor.exitCalls(), 1, "the leader's exit");
        _assertExitBenchmark(909_090_909_090_909_090, 11e26);

        vm.warp(start + 5);
        _syncAt(900);
        assertEq(executor.exitCalls(), 1, "above E, but cooling down");
        vm.warp(start + 25);
        _syncAt(700);
        assertEq(executor.exitCalls(), 1, "cooled down, but under E");
        IReactive.LogRecord memory back = _syncAt(900);
        assertEq(executor.exitCalls(), 2, "back above E");
        IWingmanExecutor.Exit memory retry = executor.lastExit();
        assertEq(uint256(retry.kind), uint256(IWingmanExecutor.ExitKind.LeaderExit));
        assertEq(retry.eventId, keccak256(abi.encode(back)), "set off by that Sync");
        _assertExitBenchmark(909_090_909_090_909_090, 11e26);
    }

    /// The leader moves more out before any Sync: the second estimate, from the same recorded reserves and 4e26
    /// tokens (1e18 * 1e27 / 1.4e27 WETH against 1.4e27), is the one requested and the one a retry waits for. A
    /// price of 0.75 is under the first estimate (about 0.83) but over the second (about 0.51).
    function test_secondLeaderTransfer_replacesTheEstimate() public {
        _openAt(1000, type(uint256).max, 0);
        uint256 start = vm.getBlockTimestamp();
        _emitTransfer(token, leader, address(pool), 1e26);
        _react(FeeMode.Subsidized);
        vm.warp(start + 1);
        _emitTransfer(token, leader, address(pool), 4e26);
        _react(FeeMode.Subsidized);
        assertEq(executor.exitCalls(), 2, "every leader transfer is requested at once");
        _assertExitBenchmark(714_285_714_285_714_285, 14e26);

        vm.warp(start + 21);
        _syncAt(750);
        assertEq(executor.exitCalls(), 3, "retried against the second estimate");
        _assertExitBenchmark(714_285_714_285_714_285, 14e26);
    }

    /// The leader moves tokens to another wallet of its own, not into the pool: the estimate assumes a sale that did
    /// not happen, so the floor is looser than it needs to be, and the exit is still requested.
    function test_leaderTransferToAnotherWallet_stillRequestsAnExit() public {
        _emitPositionOpened(address(token), address(pool), 5e17, 9e26);
        _react(FeeMode.Subsidized);
        _emitTransfer(token, leader, makeAddr("leader's other wallet"), 1e26);
        _react(FeeMode.Subsidized);
        assertEq(executor.exitCalls(), 1);
        _assertExitBenchmark(45e16, 1e27);
    }

    /// Tracking always starts with PositionOpened's reserves, which a real pool never reports as zero; if they were,
    /// the estimate is 1 wei of WETH against the tokens moved out: no floor, and no division by zero.
    function test_leaderTransferWithoutRecordedReserves_requestsAnExitWithoutAFloor() public {
        _open(address(token), address(pool), 0, 0);
        IReactive.LogRecord memory transfer =
            _transferRecord(address(token), leader, address(pool), abi.encode(uint256(5e24)));
        vm.expectCall(Config.SYSTEM_CONTRACT, _exitRequest(transfer, 1, 5e24, IWingmanExecutor.ExitKind.LeaderExit));
        vm.prank(Config.SYSTEM_CONTRACT);
        reactive.react(transfer);
    }

    /// An ERC-20 can report any amount; no sale can push a V2 reserve past uint112, so the estimate is capped there.
    function test_hugeLeaderTransfer_doesNotRevert() public {
        _open(address(token), address(pool), 5e17, 9e26);
        IReactive.LogRecord memory transfer =
            _transferRecord(address(token), leader, address(pool), abi.encode(type(uint256).max));
        vm.expectCall(
            Config.SYSTEM_CONTRACT,
            _exitRequest(
                transfer,
                uint112(uint256(5e17) * 9e26 / type(uint112).max),
                type(uint112).max,
                IWingmanExecutor.ExitKind.LeaderExit
            )
        );
        vm.prank(Config.SYSTEM_CONTRACT);
        reactive.react(transfer);
    }

    /// A Sync that reaches the take-profit line while a leader exit is due for a retry asks for one exit, the take
    /// profit: two requests from one Sync would share an eventId, and the executor would drop the second.
    function test_oneSync_requestsAtMostOneExit() public {
        _openAt(1000, _line(1500), 0);
        uint256 start = vm.getBlockTimestamp();
        _emitTransfer(token, leader, address(pool), 1e26);
        _react(FeeMode.Subsidized);
        vm.warp(start + 20);
        _syncAt(1600);
        assertEq(executor.exitCalls(), 2, "one more request, not two");
        assertEq(uint256(executor.lastExit().kind), uint256(IWingmanExecutor.ExitKind.TakeProfit));
    }

    /// With WETH as token1 the pool reports (token, WETH); the estimate comes back in that order.
    function test_leaderExitEstimate_withWethAsToken1() public {
        WingmanReactive wethLast = _deployReactive(leader, WETH_LAST);
        vm.prank(follower);
        wethLast.setExecutor(address(executor));
        vm.prank(Config.SYSTEM_CONTRACT);
        wethLast.react(
            _positionRecord(
                IWingmanExecutor.PositionOpened.selector,
                address(token),
                address(pool),
                _openedData(uint112(TOKENS), 1e18)
            )
        );
        _emitTransfer(token, leader, address(pool), 1e26);
        _react(FeeMode.Subsidized);
        assertEq(executor.exitCalls(), 1);
        IWingmanExecutor.Exit memory exit = executor.lastExit();
        assertEq(exit.reserve0, 11e26, "token side first");
        assertEq(exit.reserve1, 909_090_909_090_909_090, "WETH side second");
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

    /// Closing a position forgets its cooldowns and its pending leader exit: a new position in the same pool starts
    /// clean, and its first take profit is requested at once.
    function test_reopenedPosition_startsWithoutOldState() public {
        _openAt(1000, _line(1500), _line(700));
        _syncAt(1600); // take profit requested: its cooldown runs
        _emitTransfer(token, leader, address(pool), 1e25);
        _react(FeeMode.Subsidized); // leader exit requested: E is pending
        _syncAt(690); // stop loss requested: its cooldown runs
        assertEq(executor.exitCalls(), 3);
        _close(address(token), address(pool));

        _openAt(1000, _line(1500), _line(700));
        WingmanReactive.Tracked memory tracked = _tracked(address(pool));
        assertEq(tracked.takeProfitAt, 0);
        assertEq(tracked.stopLossAt, 0);
        assertEq(tracked.leaderExitAt, 0);
        assertEq(tracked.leaderExit.reserve0, 0, "no pending leader exit");
        assertEq(tracked.leaderExit.reserve1, 0);
        assertEq(tracked.windowEndsAt, 0, "no stop-loss window open");
        assertEq(tracked.stopLossBench.reserve0, 0);
        assertEq(tracked.windowMax.reserve0, 0);
        _syncAt(1600);
        assertEq(executor.exitCalls(), 4, "requested at once");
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
        uint256 start = vm.getBlockTimestamp();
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
        uint256 start = vm.getBlockTimestamp();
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

    // ---------------------------------------------------------------- the stop-loss window

    /// The review's sequence: a dip and buy-back in one transaction starts the stop loss's cooldown, a deep dump lands
    /// just before it ends, and a small trade follows. The request then still carries the price before the dump.
    function test_stopLoss_whiteTriggerThenLateDump_keepsThePriceBeforeTheDump() public {
        _openAt(1000, _line(1500), _line(700));
        uint256 start = vm.getBlockTimestamp();
        _syncAt(690); // crosses: requested against 1000
        _syncAt(1000); // bought back in the same transaction: back above the line
        vm.warp(start + 19);
        _syncAt(300); // crosses again; the cooldown holds the request
        assertEq(executor.exitCalls(), 1);
        vm.warp(start + 20);
        IReactive.LogRecord memory trade = _syncAt(300);
        assertEq(executor.exitCalls(), 2);
        _assertLastExit(trade, 1000, IWingmanExecutor.ExitKind.StopLoss);
    }

    /// The only test that tells the window's highest price from "switch to the current price after 20 s": a dip held
    /// under the line for 20 s, then a deep dump just before the trade that ends the window.
    function test_stopLoss_shallowHoldThenDeepDump_needsTheDumpToStand() public {
        _openAt(1000, _line(1500), _line(700));
        uint256 start = vm.getBlockTimestamp();
        _syncAt(690); // crosses: requested against 1000, window opens at 690
        vm.warp(start + 19);
        _syncAt(300); // inside the window, below its highest price
        vm.warp(start + 20);
        IReactive.LogRecord memory first = _syncAt(300); // window ends: the benchmark is 690, not 300
        _assertLastExit(first, 690, IWingmanExecutor.ExitKind.StopLoss);
        vm.warp(start + 40);
        IReactive.LogRecord memory second = _syncAt(300); // 300 stood through a whole window
        _assertLastExit(second, 300, IWingmanExecutor.ExitKind.StopLoss);
    }

    /// Someone buys inside the window: its highest price goes up with them, and the trade before the window ends
    /// (520) is not the benchmark.
    function test_stopLoss_buyInsideTheWindowRaisesTheBenchmark() public {
        _openAt(1000, _line(1500), _line(700));
        uint256 start = vm.getBlockTimestamp();
        _syncAt(500); // crosses: requested against 1000
        vm.warp(start + 10);
        _syncAt(650);
        vm.warp(start + 15);
        _syncAt(520);
        vm.warp(start + 20);
        IReactive.LogRecord memory log = _syncAt(550);
        assertEq(executor.exitCalls(), 2);
        _assertLastExit(log, 650, IWingmanExecutor.ExitKind.StopLoss);
    }

    /// A real crash that stays down: blocked once against the price before it, then sold against the crash's own
    /// prices once a window of them has passed.
    function test_stopLoss_realCrash_followsAfterAWindow() public {
        _openAt(1000, _line(1500), _line(700));
        uint256 start = vm.getBlockTimestamp();
        IReactive.LogRecord memory crash = _syncAt(300);
        _assertLastExit(crash, 1000, IWingmanExecutor.ExitKind.StopLoss);
        vm.warp(start + 5);
        _syncAt(310);
        vm.warp(start + 12);
        _syncAt(300);
        vm.warp(start + 21);
        IReactive.LogRecord memory later = _syncAt(290);
        assertEq(executor.exitCalls(), 2);
        _assertLastExit(later, 310, IWingmanExecutor.ExitKind.StopLoss);
    }

    /// Back above the line clears the window: the next crossing starts from the price just before it.
    function test_stopLoss_backAboveTheLine_startsOver() public {
        _openAt(1000, _line(1500), _line(700));
        uint256 start = vm.getBlockTimestamp();
        _syncAt(690);
        vm.warp(start + 5);
        _syncAt(800);
        vm.warp(start + 30);
        IReactive.LogRecord memory log = _syncAt(690);
        assertEq(executor.exitCalls(), 2);
        _assertLastExit(log, 800, IWingmanExecutor.ExitKind.StopLoss);
    }

    /// The window moves on every Sync, not only when a request is sent: here it ends at +30 while the stop loss is
    /// cooling down. A window that only moved with requests would give 400 (the highest of +10 to +40) at +40.
    function test_stopLoss_windowRollsWhileTheStopLossCoolsDown() public {
        _openAt(1000, _line(1500), _line(700));
        uint256 start = vm.getBlockTimestamp();
        _syncAt(690);
        _syncAt(1000); // the dip and buy-back
        vm.warp(start + 10);
        _syncAt(300); // crosses: window opens, the cooldown holds the request
        vm.warp(start + 20);
        IReactive.LogRecord memory first = _syncAt(310);
        _assertLastExit(first, 1000, IWingmanExecutor.ExitKind.StopLoss);
        vm.warp(start + 30);
        _syncAt(300); // the window from +10 ends here: the benchmark becomes 310
        vm.warp(start + 35);
        _syncAt(400);
        assertEq(executor.exitCalls(), 2, "cooling down until +40");
        vm.warp(start + 40);
        IReactive.LogRecord memory second = _syncAt(290);
        assertEq(executor.exitCalls(), 3);
        _assertLastExit(second, 310, IWingmanExecutor.ExitKind.StopLoss);
    }

    // ---------------------------------------------------------------- following and untracking

    /// stopFollowing ends copy buys with the same criteria the constructor subscribed with, or nothing would stop.
    function test_stopFollowing_unsubscribesTheLeaderSwapsWithTheSameArguments() public {
        vm.expectCall(Config.SYSTEM_CONTRACT, _leaderSwapsCall(ISubscriptionService.unsubscribe.selector));
        vm.expectEmit(address(reactive));
        emit WingmanReactive.FollowingSet(false);
        vm.prank(follower);
        reactive.stopFollowing();
        assertFalse(reactive.following());
    }

    /// A leader buy the network delivers before the unsubscription takes effect is not copied.
    function test_stopFollowing_lateSwapIsNotCopied() public {
        vm.prank(follower);
        reactive.stopFollowing();
        vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
        vm.prank(Config.SYSTEM_CONTRACT);
        reactive.react(_record(address(pool), IN, 0, 0, OUT, leader));
    }

    function test_resumeFollowing_subscribesAgainAndCopies() public {
        vm.prank(follower);
        reactive.stopFollowing();
        vm.expectCall(Config.SYSTEM_CONTRACT, _leaderSwapsCall(ISubscriptionService.subscribe.selector));
        vm.expectEmit(address(reactive));
        emit WingmanReactive.FollowingSet(true);
        vm.prank(follower);
        reactive.resumeFollowing();
        assertTrue(reactive.following());

        _swap(pool, IN, 0, 0, OUT, leader);
        _react(FeeMode.Subsidized);
        assertEq(executor.calls(), 1, "copied again");
    }

    /// A second stop or resume would subscribe twice (two copy-buy requests per leader buy) or unsubscribe nothing.
    function test_followingSwitches_onlyOwner_andRefuseRepeats() public {
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(WingmanReactive.NotOwner.selector);
        reactive.stopFollowing();
        vm.prank(stranger);
        vm.expectRevert(WingmanReactive.NotOwner.selector);
        reactive.resumeFollowing();

        vm.prank(follower);
        vm.expectRevert(WingmanReactive.AlreadyFollowing.selector);
        reactive.resumeFollowing();
        vm.prank(follower);
        reactive.stopFollowing();
        vm.prank(follower);
        vm.expectRevert(WingmanReactive.NotFollowing.selector);
        reactive.stopFollowing();
    }

    /// For a PositionClosed WingmanReactive missed: the pool is forgotten and its Sync subscription stopped, so the
    /// leader's later transfers of that token and the pool's trades no longer ask for exits.
    function test_untrack_clearsTrackingAndUnsubscribesTheSync() public {
        _open(address(token), address(pool), 5e17, 9e26, PoolPrice.spot(6e17, 8e26), 0);
        vm.expectCall(
            Config.SYSTEM_CONTRACT, _syncSubscriptionCall(ISubscriptionService.unsubscribe.selector, address(pool))
        );
        vm.expectEmit(address(reactive));
        emit WingmanReactive.Untracked(address(token), address(pool));
        vm.prank(follower);
        reactive.untrack(address(token));
        assertEq(reactive.poolOf(address(token)), address(0));
        (uint112 reserve0, uint112 reserve1) = reactive.reservesOf(address(pool));
        assertEq(reserve0, 0);
        assertEq(reserve1, 0);
        assertEq(_tracked(address(pool)).token, address(0));

        vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
        vm.startPrank(Config.SYSTEM_CONTRACT);
        reactive.react(_transferRecord(address(token), leader, address(pool), abi.encode(uint256(1e25))));
        reactive.react(_syncRecord(address(pool), 6e17, 8e26)); // at the take-profit line it had
        vm.stopPrank();
    }

    function test_untrack_onlyOwner_andOnlyTracked() public {
        _open(address(token), address(pool), 5e17, 9e26);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(WingmanReactive.NotOwner.selector);
        reactive.untrack(address(token));
        vm.prank(follower);
        vm.expectRevert(WingmanReactive.NotTracked.selector);
        reactive.untrack(address(otherToken));
    }

    /// The PositionClosed that untrack stood in for may still arrive: it must not unsubscribe a second time.
    function test_positionClosedAfterUntrack_doesNotUnsubscribeAgain() public {
        _open(address(token), address(pool), 5e17, 9e26);
        vm.prank(follower);
        reactive.untrack(address(token));
        vm.expectCall(
            Config.SYSTEM_CONTRACT, _syncSubscriptionCall(ISubscriptionService.unsubscribe.selector, address(pool)), 0
        );
        _close(address(token), address(pool));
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
        (
            tracked.token,
            tracked.takeProfitAt,
            tracked.stopLossAt,
            tracked.leaderExitAt,
            tracked.takeProfitPrice,
            tracked.stopLossPrice,
            tracked.leaderExit,
            tracked.stopLossBench,
            tracked.windowMax,
            tracked.windowEndsAt
        ) = reactive.trackedOf(pool_);
    }

    /// @dev The last exit delivered carried these reserves (in the pool's order) as its benchmark.
    function _assertExitBenchmark(uint112 reserve0, uint112 reserve1) internal view {
        assertEq(executor.lastExit().reserve0, reserve0, "benchmark reserve0");
        assertEq(executor.lastExit().reserve1, reserve1, "benchmark reserve1");
    }

    /// @dev The callback request WingmanReactive makes for an exit set off by `log`, with this benchmark.
    function _exitRequest(
        IReactive.LogRecord memory log,
        uint112 reserve0,
        uint112 reserve1,
        IWingmanExecutor.ExitKind kind
    ) internal view returns (bytes memory) {
        IWingmanExecutor.Exit memory exit = IWingmanExecutor.Exit({
            eventId: keccak256(abi.encode(log)),
            txHash: bytes32(log.txHash),
            logIndex: log.logIndex,
            token: log.contractAddress,
            reserve0: reserve0,
            reserve1: reserve1,
            kind: kind
        });
        return abi.encodeCall(
            ISystemContract.requestCallbackV_1_0,
            (ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: Config.BASE_SEPOLIA_CHAIN_ID,
                    recipient: address(executor),
                    gasLimit: 1_000_000,
                    payload: abi.encodeCall(IWingmanExecutor.onExit, (address(0), exit))
                }))
        );
    }

    function _close(address token_, address pool_) internal {
        vm.prank(Config.SYSTEM_CONTRACT);
        reactive.react(
            _positionRecord(IWingmanExecutor.PositionClosed.selector, token_, pool_, abi.encode(uint256(0), uint256(0)))
        );
    }

    /// @dev The call that subscribes to the leader's Swaps on any pool, as the constructor does, or with unsubscribe's
    ///      selector stops it.
    function _leaderSwapsCall(bytes4 selector) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            selector,
            Config.BASE_SEPOLIA_CHAIN_ID,
            address(0),
            uint256(IUniswapV2Pair.Swap.selector),
            OmniConstants.REACTIVE_IGNORE,
            uint256(uint160(leader)),
            OmniConstants.REACTIVE_IGNORE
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
