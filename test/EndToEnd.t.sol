// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { ReactiveTest } from "reactive-test-lib/ReactiveTest.sol";
import { Config } from "../script/Config.sol";

/// @notice Full-loop tests: origin event on Base Sepolia -> WingmanReactive on Lasna -> callback to
///         WingmanExecutor. Runs on reactive-test-lib (omni branch), which deploys the real Omni
///         system contract and per-chain callback proxies into the test EVM.
contract EndToEndTest is ReactiveTest {
    address internal callbackProxy;

    function setUp() public {
        _reactiveSetUp(Config.LASNA_CHAIN_ID);
        callbackProxy = _registerChain(Config.BASE_SEPOLIA_CHAIN_ID);
    }

    /// @dev Toolchain check: the Omni system contract is etched and a callback proxy is deployed.
    function test_harnessIsUp() public view {
        assertGt(Config.SYSTEM_CONTRACT.code.length, 0, "system contract etched");
        assertGt(callbackProxy.code.length, 0, "callback proxy deployed");
    }
}
