// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @title Config
/// @notice Fixed network constants. Each value cites its official source; re-check them against
///         the source before deploying instead of relying on memory.
library Config {
    /// @dev Reactive Lasna testnet.
    ///      Source: https://dev.reactive.network/origins-and-destinations (checked 2026-12-03)
    uint256 internal constant LASNA_CHAIN_ID = 5318007;

    /// @dev Omni system contract, also hardcoded as `SYSTEM` in reactive-lib-omni's AbstractReactive.
    ///      Source: https://dev.reactive.network/origins-and-destinations (checked 2026-12-03)
    address internal constant SYSTEM_CONTRACT = 0x8888888888888888888888888888888888888888;

    /// @dev Base Sepolia.
    ///      Source: https://dev.reactive.network/origins-and-destinations (checked 2026-12-03)
    uint256 internal constant BASE_SEPOLIA_CHAIN_ID = 84532;

    /// @dev Reactive callback proxy on Base Sepolia; callback contracts trust it as service provider.
    ///      Source: https://dev.reactive.network/origins-and-destinations#callback-proxy-address
    ///      (checked 2026-12-03, contract code present on-chain)
    address internal constant BASE_SEPOLIA_CALLBACK_PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;

    /// @dev WETH9 predeploy on OP Stack chains, Base Sepolia included.
    ///      Source: https://specs.optimism.io/protocol/predeploys.html (checked 2026-12-03, symbol() == "WETH")
    address internal constant BASE_SEPOLIA_WETH = 0x4200000000000000000000000000000000000006;
}
