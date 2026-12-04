// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";

/// @notice Stand-in for the Reactive callback proxy: tests call the executor from its address, and it reports a
///         debt the executor can cover. The real proxy is system-smart-contracts' omni CallbackProxy.
contract MockCallbackProxy is IPayable {
    uint256 internal owed;

    function setDebt(uint256 amount) external {
        owed = amount;
    }

    function debt(address) external view returns (uint256) {
        return owed;
    }

    receive() external payable { }
}
