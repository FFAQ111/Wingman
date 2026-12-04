// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IUniswapV2Pair } from "./interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "./interfaces/IWingmanExecutor.sol";

/// @title WingmanReactive
/// @notice The follower's contract on Reactive Lasna. It subscribes to Uniswap V2 Swaps that pay the leader on the
///         trading chain and asks the network to call the follower's WingmanExecutor with each one; the executor
///         checks the trade again before copying it. Fees (lREACT) come out of this contract's own balance.
contract WingmanReactive is AbstractReactive {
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

    event ExecutorSet(address executor);

    error NotOwner();
    error ExecutorAlreadySet();
    error ZeroAddress();

    modifier onlyOwner() {
        _onlyOwner();
        _;
    }

    /// @notice Subscribes to every pool's Swap that pays the leader; the executor checks the pool against the factory.
    ///         Send lREACT with the deployment to fund the fees.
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
    }

    /// @notice Called by the system contract for each subscribed event. A Swap that paid the leader and can be a buy
    ///         goes to the executor's onLeaderSwap; anything else returns without a callback, since a revert would be
    ///         charged all the same. Design: docs/superpowers/specs/2026-12-04-reactive-swap-design.md.
    function react(LogRecord calldata log) external onlySystem {
        if (log.topic0 != uint256(IUniswapV2Pair.Swap.selector)) return; // later subscriptions arrive here too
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
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: TRADING_CHAIN_ID,
                recipient: executor_,
                gasLimit: CALLBACK_GAS_LIMIT,
                // The network replaces address(0) with this contract's address, which the executor checks.
                payload: abi.encodeCall(IWingmanExecutor.onLeaderSwap, (address(0), swap))
            })
        );
    }

    /// @notice Points the callbacks at the follower's WingmanExecutor. Only once: a redeploy replaces both contracts.
    function setExecutor(address executor_) external onlyOwner {
        require(executor == address(0), ExecutorAlreadySet());
        require(executor_ != address(0), ZeroAddress());
        executor = executor_;
        emit ExecutorSet(executor_);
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
}
