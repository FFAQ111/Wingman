// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { Config } from "./Config.sol";
import { Launchpad } from "../src/demo/Launchpad.sol";
import { V2Factory } from "../src/demo/V2Factory.sol";
import { V2Router } from "../src/demo/V2Router.sol";
import { IWETH } from "../src/interfaces/IWETH.sol";

/// @title DeployMarket — step 01, market account, Base Sepolia
/// @notice Deploys the demo market: the factory that registers real pools, the launchpad WingmanExecutor trusts, and
///         the router the leader buys through. WETH is the chain's predeploy.
contract DeployMarket is Script {
    function run() external returns (V2Factory factory, Launchpad launchpad, V2Router router) {
        require(block.chainid == Config.BASE_SEPOLIA_CHAIN_ID, "run with --rpc-url base_sepolia");
        IWETH weth = IWETH(Config.BASE_SEPOLIA_WETH);

        vm.startBroadcast();
        factory = new V2Factory();
        launchpad = new Launchpad(factory, weth);
        router = new V2Router(factory, weth);
        vm.stopBroadcast();

        console.log("Put these in .env:");
        console.log("FACTORY=%s", address(factory));
        console.log("LAUNCHPAD=%s", address(launchpad));
        console.log("ROUTER=%s", address(router));
    }
}
