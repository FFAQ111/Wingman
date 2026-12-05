// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @title IWingmanExecutor
/// @notice The cross-chain interface between WingmanReactive (Reactive Lasna) and WingmanExecutor (Base Sepolia).
///         WingmanReactive builds callback payloads with abi.encodeCall on these functions and subscribes to these
///         events by .selector, so changing a signature breaks the build instead of silently breaking the loop.
///         The events and structs are final; Status and ExitKind only grow at the end.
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

    /// @notice Why WingmanReactive asks to sell a position. Append new values only.
    enum ExitKind {
        LeaderExit, // the leader moved the token out: a Transfer with the leader as sender
        TakeProfit, // the pool's price reached the position's take-profit price
        StopLoss // the pool's price fell to the position's stop-loss price
    }

    /// @notice A request to sell one whole position, with the benchmark WingmanReactive chose for it.
    struct Exit {
        bytes32 eventId; // keccak256(abi.encode(log)) of the LogRecord that triggered the exit; handled once
        bytes32 txHash; // origin transaction (LogRecord.txHash)
        uint256 logIndex;
        address token; // the position to sell
        // The benchmark for the least WETH the sale may bring, as reserves in the pool's order (as in Sync): for
        // LeaderExit, the pool as estimated after the leader's own sale; for StopLoss, the price the stop-loss rule
        // holds; for TakeProfit, the Sync that set it off (a take profit has no floor, so it is not used).
        uint112 reserve0;
        uint112 reserve1;
        ExitKind kind;
    }

    /// @notice What a callback did: bought, sold, or which check stopped it. Append new values only: trace scripts
    ///         read the number.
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
        PriceDrift,
        Exited,
        NoPosition,
        ExitSlippage,
        TriggerNotMet // a take profit or stop loss whose line the pool's price no longer meets when the callback lands
    }

    /// @notice Emitted by every callback, whatever happened.
    event CallbackHandled(bytes32 indexed eventId, bytes32 indexed txHash, uint256 logIndex, Status status);

    /// @notice Emitted when a copy buy opens a position. `reserve0` and `reserve1` are the pool's reserves right after
    ///         the buy, in the pool's order as in Sync: WingmanReactive's first exit benchmark. The prices are WETH per
    ///         smallest token unit as UQ112x112 (times 2^112), from our average price `wethIn / tokensOut`.
    event PositionOpened(
        address indexed token,
        address indexed pool,
        uint256 wethIn,
        uint256 tokensOut,
        uint112 reserve0,
        uint112 reserve1,
        uint256 takeProfitPrice,
        uint256 stopLossPrice
    );

    /// @notice Emitted whenever a position closes, however: sold on the leader's exit, take profit, stop loss or the
    ///         owner's closePosition, or sent to the owner unsold by withdrawPosition. `tokensIn` is the whole
    ///         position; `wethOut` went straight to the owner, and is zero only for withdrawPosition.
    event PositionClosed(address indexed token, address indexed pool, uint256 tokensIn, uint256 wethOut);

    /// @notice Callback for a Swap that paid the leader. The callback proxy puts WingmanReactive's address in
    ///         `callbackSender`; the executor accepts calls only from the proxy and only with that sender.
    function onLeaderSwap(address callbackSender, LeaderSwap calldata swap) external;

    /// @notice Callback asking to sell a whole position: the leader moved the token out, or the pool's price reached
    ///         the take-profit or stop-loss line. As with onLeaderSwap, the callback proxy puts WingmanReactive's
    ///         address in `callbackSender`, and the executor accepts calls only from the proxy and only with that
    ///         sender.
    function onExit(address callbackSender, Exit calldata exit) external;
}
