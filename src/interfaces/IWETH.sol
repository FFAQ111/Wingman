// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IERC20 } from "forge-std/interfaces/IERC20.sol";

/// @notice The part of WETH9 the demo market uses. On Base Sepolia it is the OP Stack predeploy
///         (Config.BASE_SEPOLIA_WETH).
interface IWETH is IERC20 {
    function deposit() external payable;

    /// @notice Burns `amount` of the caller's WETH and sends the caller that much ETH. WETH9 sends it with
    ///         `transfer`, so a contract caller's `receive()` gets only 2,300 gas.
    function withdraw(uint256 amount) external;
}
