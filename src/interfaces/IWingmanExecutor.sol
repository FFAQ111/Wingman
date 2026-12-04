// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @title IWingmanExecutor
/// @notice The cross-chain interface between WingmanReactive (Reactive Lasna) and WingmanExecutor (Base Sepolia).
///         WingmanReactive builds callback payloads with abi.encodeCall on these functions and subscribes to these
///         events by .selector, so changing a signature breaks the build instead of silently breaking the loop.
interface IWingmanExecutor {
    /// @notice A Uniswap V2 Swap whose recipient (topic2) is the leader, as WingmanReactive saw it.
    struct LeaderSwap {
        bytes32 eventId; // keccak256(abi.encode(log)) of the Swap LogRecord; each event is handled once
        bytes32 txHash; // origin transaction (LogRecord.txHash), so each callback points back at its source
        uint256 logIndex;
        address pool; // the contract that emitted the Swap; counts only once checked against the factory
        address leader; // the Swap's recipient (topic2)
        uint256 amount0In;
        uint256 amount1In;
        uint256 amount0Out;
        uint256 amount1Out;
    }

    /// @notice What a callback did: bought, or which check stopped it. Append new values only: trace scripts read
    ///         the number.
    enum Status {
        Bought,
        Duplicate,
        NotFactoryPool,
        NotWethPool,
        NotLaunched,
        NotBuy,
        LeaderTooSmall,
        LeaderSold,
        Holding,
        MaxPositions,
        DailyCap,
        NoFunds,
        PriceDrift
    }

    /// @notice Emitted by every callback, whatever happened.
    event CallbackHandled(bytes32 indexed eventId, bytes32 indexed txHash, uint256 logIndex, Status status);

    /// @notice Emitted when a copy buy opens a position.
    event PositionOpened(address indexed token, address indexed pool, uint256 wethIn, uint256 tokensOut);

    /// @notice Callback for a Swap that paid the leader. The callback proxy puts WingmanReactive's address in
    ///         `callbackSender`; the executor accepts calls only from the proxy and only with that sender.
    function onLeaderSwap(address callbackSender, LeaderSwap calldata swap) external;
}
