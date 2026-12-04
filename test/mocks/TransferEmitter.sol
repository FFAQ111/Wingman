// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IERC20 } from "forge-std/interfaces/IERC20.sol";

/// @notice Poses as a token on Base Sepolia: emits ERC-20 Transfers with any sender. Any contract can emit a Transfer
///         naming the leader as sender, and WingmanReactive sees only the event.
contract TransferEmitter {
    function emitTransfer(address from, address to, uint256 value) external {
        emit IERC20.Transfer(from, to, value);
    }
}
