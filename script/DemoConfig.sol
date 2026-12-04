// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @title DemoConfig
/// @notice The demo's own numbers, shared by the tests and the deploy scripts. Unlike Config, these are choices
///         rather than network facts; test/WingmanExecutor.t.sol checks that they still work together.
library DemoConfig {
    /// @dev Swap fee of the demo V2Pair in basis points (0.3%, as Uniswap V2), passed to WingmanExecutor.
    uint256 internal constant FEE_BPS = 30;
}
