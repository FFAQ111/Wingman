// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Vm } from "forge-std/Vm.sol";
import { IWingmanExecutor } from "../src/interfaces/IWingmanExecutor.sol";

/// @title Rehearsal
/// @notice What steps 06, 07 and 08 share to rehearse a callback on the fork before broadcasting: the executor's
///         verdict, read from its CallbackHandled, and the verdict's name.
library Rehearsal {
    /// @dev The status in the executor's CallbackHandled; every callback that does not revert emits one.
    function handledStatus(Vm.Log[] memory logs, address executor) internal pure returns (IWingmanExecutor.Status) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != executor || logs[i].topics[0] != IWingmanExecutor.CallbackHandled.selector) {
                continue;
            }
            (, IWingmanExecutor.Status status) = abi.decode(logs[i].data, (uint256, IWingmanExecutor.Status));
            return status;
        }
        revert("rehearsal: the executor reported no status");
    }

    /// @dev Names in the order of IWingmanExecutor.Status, which only grows at the end.
    function statusName(IWingmanExecutor.Status status) internal pure returns (string memory) {
        string[17] memory names = [
            "Bought",
            "Duplicate",
            "NotFactoryPool",
            "NotWethPool",
            "NotLaunched",
            "NotBuy",
            "LeaderTooSmall",
            "LeaderSold",
            "Holding",
            "MaxPositions",
            "DailyCap",
            "NoFunds",
            "PriceDrift",
            "Exited",
            "NoPosition",
            "ExitSlippage",
            "TriggerNotMet"
        ];
        return names[uint8(status)];
    }
}
