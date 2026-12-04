// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { Config } from "./Config.sol";
import { DemoConfig } from "./DemoConfig.sol";
import { Launchpad } from "../src/demo/Launchpad.sol";

/// @title Launch — step 05, market account, Base Sepolia
/// @notice Launches a new demo token with a POOL_ETH pool. Every trial run uses a new token: the executor skips a
///         token it still holds (Holding), and a position stays open until the leader exits or the owner closes it.
contract Launch is Script {
    function run() external returns (address token, address pool) {
        require(block.chainid == Config.BASE_SEPOLIA_CHAIN_ID, "run with --rpc-url base_sepolia");
        Launchpad launchpad = Launchpad(vm.envAddress("LAUNCHPAD"));

        vm.startBroadcast();
        (token, pool) = launchpad.launch{ value: DemoConfig.POOL_ETH }("Wingman Demo", "WDEMO");
        vm.stopBroadcast();

        console.log("New pool %s. Put this in .env:", pool);
        console.log("TOKEN=%s", token);
    }
}
