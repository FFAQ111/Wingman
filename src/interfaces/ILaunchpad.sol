// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @title ILaunchpad
/// @notice What WingmanExecutor asks a whitelisted launchpad: did it issue this token? A whitelisted launchpad's
///         tokens cannot block selling, so the executor never buys a honeypot.
interface ILaunchpad {
    function isLaunched(address token) external view returns (bool);
}
