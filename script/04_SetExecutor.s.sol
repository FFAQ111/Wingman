// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { Config } from "./Config.sol";
import { WingmanReactive } from "../src/WingmanReactive.sol";

/// @title SetExecutor — step 04, follower account, Lasna
/// @notice Points WingmanReactive's callbacks at the executor from step 03. It can be set only once: a redeploy
///         replaces both contracts.
contract SetExecutor is Script {
    function run() external {
        require(block.chainid == Config.LASNA_CHAIN_ID, "run with --rpc-url lasna");
        WingmanReactive reactive = WingmanReactive(payable(vm.envAddress("REACTIVE")));
        address executor = vm.envAddress("EXECUTOR");

        vm.startBroadcast();
        reactive.setExecutor(executor);
        vm.stopBroadcast();

        console.log("WingmanReactive %s now calls back executor %s", address(reactive), executor);
    }
}
