// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IWingmanExecutor } from "../../src/interfaces/IWingmanExecutor.sol";

/// @notice Stands in for WingmanExecutor on Base Sepolia: records what each callback delivered, and emits the position
///         events WingmanReactive follows on demand. It checks no caller: the real executor's two guards are tested
///         in WingmanExecutor.t.sol.
contract RecordingExecutor is IWingmanExecutor {
    uint256 public calls;
    uint256 public exitCalls;
    address public lastSender;
    LeaderSwap internal last;
    Exit internal lastExitCall;

    function onLeaderSwap(address callbackSender, LeaderSwap calldata swap) external {
        ++calls;
        lastSender = callbackSender;
        last = swap;
    }

    function onExit(address callbackSender, Exit calldata exit) external {
        ++exitCalls;
        lastSender = callbackSender;
        lastExitCall = exit;
    }

    /// @dev The other fields are zero: WingmanReactive reads only the token, the pool and the reserves.
    function emitPositionOpened(address token, address pool, uint112 reserve0, uint112 reserve1) external {
        emit PositionOpened(token, pool, 0, 0, reserve0, reserve1, 0, 0);
    }

    function emitPositionClosed(address token, address pool) external {
        emit PositionClosed(token, pool, 0, 0);
    }

    function lastSwap() external view returns (LeaderSwap memory) {
        return last;
    }

    function lastExit() external view returns (Exit memory) {
        return lastExitCall;
    }
}
