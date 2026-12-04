// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { console2 } from "forge-std/Test.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISubscriptionService } from "@reactive/src/interfaces/ISubscriptionService.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { CallbackResult, FeeMode, ReactiveTest } from "reactive-test-lib/ReactiveTest.sol";
import { OmniConstants } from "reactive-test-lib/OmniConstants.sol";
import { Config } from "../script/Config.sol";
import { WingmanReactive } from "../src/WingmanReactive.sol";
import { IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "../src/interfaces/IWingmanExecutor.sol";
import { RecordingExecutor } from "./mocks/RecordingExecutor.sol";
import { SwapEmitter } from "./mocks/SwapEmitter.sol";

/// @notice WingmanReactive on reactive-test-lib (omni branch), which runs the real Omni system contract and callback
///         proxy: Swaps emitted on Base Sepolia reach react() on Lasna, and the callbacks it requests reach a recording
///         stand-in for the executor. Cases test-lib cannot produce (a real txHash, malformed data) call react()
///         directly as the system contract.
contract WingmanReactiveTest is ReactiveTest {
    /// @dev Neutral amounts: on the Reactive side nothing says which of the pool's tokens is WETH.
    uint256 internal constant IN = 0.00005 ether;
    uint256 internal constant OUT = 1_000e18;

    address internal follower = makeAddr("follower");
    address internal leader = makeAddr("leader");

    SwapEmitter internal pool;
    SwapEmitter internal otherPool;
    RecordingExecutor internal executor;
    WingmanReactive internal reactive;

    function setUp() public {
        _reactiveSetUp(Config.LASNA_CHAIN_ID);
        _registerChain(Config.BASE_SEPOLIA_CHAIN_ID);

        _switchToChain(Config.BASE_SEPOLIA_CHAIN_ID);
        pool = new SwapEmitter();
        otherPool = new SwapEmitter();
        executor = new RecordingExecutor();
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, address(pool));
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, address(otherPool));
        _registerContract(Config.BASE_SEPOLIA_CHAIN_ID, address(executor));

        _switchToChain(Config.LASNA_CHAIN_ID);
        reactive = _deployReactive(leader);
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
        new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, leader);
    }

    function test_constructor_refusesZeroLeader() public {
        vm.expectRevert(WingmanReactive.ZeroAddress.selector);
        new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, address(0));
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
        WingmanReactive fresh = _deployReactive(otherLeader);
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

    function test_react_gasStaysFarBelowTheCap() public {
        IReactive.LogRecord memory log = _record(address(pool), IN, 0, 0, OUT, leader);
        vm.prank(Config.SYSTEM_CONTRACT);
        uint256 gasBefore = gasleft();
        reactive.react(log);
        uint256 used = gasBefore - gasleft();
        console2.log("react() gas:", used);
        assertLt(used, 300_000, "react() gets at most 900,000 gas");
    }

    // ---------------------------------------------------------------- owner

    function test_setExecutor_onlyOwner_nonZero_onlyOnce() public {
        WingmanReactive fresh = _deployReactive(makeAddr("other leader"));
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
        WingmanReactive funded = new WingmanReactive{ value: 1 ether }(Config.BASE_SEPOLIA_CHAIN_ID, leader);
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
    function _deployReactive(address leader_) internal returns (WingmanReactive deployed) {
        vm.prank(follower);
        deployed = new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, leader_);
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
