// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IUniswapV2Pair } from "./interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "./interfaces/IWingmanExecutor.sol";

/// @title WingmanReactive
/// @notice The follower's contract on Reactive Lasna. It follows the leader in and out: it subscribes to Uniswap V2
///         Swaps that pay the leader on the trading chain and asks the network to call the follower's WingmanExecutor
///         with each one, and it learns the executor's positions from its events and asks it to sell a position when
///         the leader moves that token out. The executor checks everything again on arrival. Fees (lREACT) come out of
///         this contract's own balance.
contract WingmanReactive is AbstractReactive {
    /// @notice A held pool's reserves as last seen, in the pool's order as in Sync.
    struct Reserves {
        uint112 reserve0;
        uint112 reserve1;
    }

    /// @notice Gas for each executor callback. Fees are charged on gas used, so the headroom costs nothing: a copy buy
    ///         measured about 225,000 gas, and this leaves over three times that even if the callback proxy's own
    ///         130,000 comes out of it.
    uint64 public constant CALLBACK_GAS_LIMIT = 1_000_000;

    /// @notice The deployer (the follower): the only account that sets the executor and withdraws lREACT.
    address public immutable OWNER;
    /// @notice Where the leader trades and the executor lives (Base Sepolia, 84532).
    uint256 public immutable TRADING_CHAIN_ID;
    /// @notice The wallet being followed.
    address public immutable LEADER;
    /// @notice WingmanExecutor on the trading chain. Set once, after deployment: the executor needs this contract's
    ///         address first, and accepts callbacks from it alone.
    address public executor;
    /// @notice The pool of each token the executor holds, from its PositionOpened until its PositionClosed.
    mapping(address token => address pool) public poolOf;
    /// @notice The latest reserves of each held token's pool: PositionOpened's, then each Sync. Zero means the pool
    ///         is not tracked; a V2 pool that has held liquidity never reports zero reserves.
    mapping(address pool => Reserves) public reservesOf;

    event ExecutorSet(address executor);

    error NotOwner();
    error ExecutorAlreadySet();
    error ZeroAddress();

    modifier onlyOwner() {
        _onlyOwner();
        _;
    }

    /// @notice Subscribes to every pool's Swap that pays the leader (the executor checks the pool against the factory)
    ///         and to every token's Transfer that the leader sends. Send lREACT with the deployment to fund the fees.
    /// @param tradingChainId Where the leader trades and the executor lives.
    /// @param leader The wallet to follow.
    constructor(uint256 tradingChainId, address leader) payable {
        require(leader != address(0), ZeroAddress());
        OWNER = msg.sender;
        TRADING_CHAIN_ID = tradingChainId;
        LEADER = leader;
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

    /// @dev A Swap that paid the leader and can be a buy goes to the executor's onLeaderSwap.
    function _onSwap(LogRecord calldata log) private {
        address executor_ = executor;
        if (executor_ == address(0)) return;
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

    /// @dev The leader moved a held token out: ask the executor to sell the whole position, with the pool's reserves
    ///      as last seen as the benchmark. Only a Transfer that moves tokens counts: most ERC-20s let anyone call
    ///      transferFrom(leader, anyone, 0) without an allowance (address poisoning does), and an ERC-721 Transfer
    ///      (same topic0) carries no data.
    function _onTransfer(LogRecord calldata log) private {
        address token = log.contractAddress;
        address pool = poolOf[token];
        if (pool == address(0)) return;
        if (log.data.length != 32 || abi.decode(log.data, (uint256)) == 0) return;

        Reserves memory reserves = reservesOf[pool];
        IWingmanExecutor.Exit memory exit = IWingmanExecutor.Exit({
            eventId: keccak256(abi.encode(log)),
            txHash: bytes32(log.txHash),
            logIndex: log.logIndex,
            token: token,
            reserve0: reserves.reserve0,
            reserve1: reserves.reserve1,
            kind: IWingmanExecutor.ExitKind.LeaderExit
        });
        // A pool is tracked only after the executor's PositionOpened, so the executor is set.
        _requestCallback(executor, abi.encodeCall(IWingmanExecutor.onExit, (address(0), exit)));
    }

    /// @dev A held pool traded: its reserves become the benchmark for the next exit.
    function _onSync(LogRecord calldata log) private {
        address pool = log.contractAddress;
        // Not tracked: a Sync can still arrive after PositionClosed, before the unsubscription takes effect.
        if (reservesOf[pool].reserve0 == 0) return;
        (uint112 reserve0, uint112 reserve1) = abi.decode(log.data, (uint112, uint112));
        reservesOf[pool] = Reserves(reserve0, reserve1);
    }

    /// @dev The executor opened a position: track its pool from the reserves after the buy and follow its Syncs. The
    ///      buy's own Sync came in the same transaction, before this subscription could take effect.
    function _onPositionOpened(LogRecord calldata log) private {
        // forge-lint: disable-next-line(unsafe-typecast) -- topic1 is PositionOpened's indexed token address
        address token = address(uint160(log.topic1));
        // forge-lint: disable-next-line(unsafe-typecast) -- topic2 is PositionOpened's indexed pool address
        address pool = address(uint160(log.topic2));
        (,, uint112 reserve0, uint112 reserve1,,) =
            abi.decode(log.data, (uint256, uint256, uint112, uint112, uint256, uint256));
        poolOf[token] = pool;
        reservesOf[pool] = Reserves(reserve0, reserve1);
        SYSTEM.subscribe(
            TRADING_CHAIN_ID,
            pool,
            uint256(IUniswapV2Pair.Sync.selector),
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    /// @dev The executor sold a position, by any path: stop tracking its pool. The arguments match the subscription
    ///      exactly, or the unsubscription would match nothing.
    function _onPositionClosed(LogRecord calldata log) private {
        // forge-lint: disable-next-line(unsafe-typecast) -- topic1 is PositionClosed's indexed token address
        address token = address(uint160(log.topic1));
        // forge-lint: disable-next-line(unsafe-typecast) -- topic2 is PositionClosed's indexed pool address
        address pool = address(uint160(log.topic2));
        delete poolOf[token];
        delete reservesOf[pool];
        SYSTEM.unsubscribe(
            TRADING_CHAIN_ID,
            pool,
            uint256(IUniswapV2Pair.Sync.selector),
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    function _requestCallback(address executor_, bytes memory payload) private {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: TRADING_CHAIN_ID, recipient: executor_, gasLimit: CALLBACK_GAS_LIMIT, payload: payload
            })
        );
    }
}
