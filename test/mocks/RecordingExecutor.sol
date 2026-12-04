// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IWingmanExecutor } from "../../src/interfaces/IWingmanExecutor.sol";

/// @notice Stands in for WingmanExecutor on Base Sepolia and records what each callback delivered. It checks no
///         caller: the real executor's two guards are tested in WingmanExecutor.t.sol.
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

    function lastSwap() external view returns (LeaderSwap memory) {
        return last;
    }

    function lastExit() external view returns (Exit memory) {
        return lastExitCall;
    }
}
