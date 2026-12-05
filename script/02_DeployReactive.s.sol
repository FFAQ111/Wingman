// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { Config } from "./Config.sol";
import { DemoConfig } from "./DemoConfig.sol";
import { WingmanReactive } from "../src/WingmanReactive.sol";

/// @title DeployReactive — step 02, follower account, Lasna
/// @notice Deploys WingmanReactive for the LEADER in .env and funds its fees with REACTIVE_FUNDING lREACT. The
///         constructor subscribes to the leader's Swaps; the executor is set in step 04, once it exists.
contract DeployReactive is Script {
    function run() external returns (WingmanReactive reactive) {
        require(block.chainid == Config.LASNA_CHAIN_ID, "run with --rpc-url lasna");
        address leader = vm.envAddress("LEADER");

        vm.startBroadcast();
        reactive = new WingmanReactive{ value: DemoConfig.REACTIVE_FUNDING }(
            Config.BASE_SEPOLIA_CHAIN_ID, leader, Config.BASE_SEPOLIA_WETH
        );
        vm.stopBroadcast();

        console.log("Put this in .env:");
        console.log("REACTIVE=%s", address(reactive));
    }
}
