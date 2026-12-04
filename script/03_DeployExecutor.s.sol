// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { Config } from "./Config.sol";
import { DemoConfig } from "./DemoConfig.sol";
import { WingmanExecutor } from "../src/WingmanExecutor.sol";
import { ILaunchpad } from "../src/interfaces/ILaunchpad.sol";
import { IUniswapV2Factory } from "../src/interfaces/IUniswapV2.sol";
import { IWETH } from "../src/interfaces/IWETH.sol";

/// @title DeployExecutor — step 03, follower account, Base Sepolia
/// @notice Deploys the follower's WingmanExecutor, which accepts callbacks only from REACTIVE through the callback
///         proxy. Then sends it EXECUTOR_FUNDING for callback fees (the constructor takes no ETH, and an unfunded
///         executor stalls in debt after its first callback), wraps DAILY_CAP of the follower's ETH and approves the
///         executor for it. The WETH stays in the follower's wallet; the allowance caps what the executor can spend.
contract DeployExecutor is Script {
    function run() external returns (WingmanExecutor executor) {
        require(block.chainid == Config.BASE_SEPOLIA_CHAIN_ID, "run with --rpc-url base_sepolia");
        address reactive = vm.envAddress("REACTIVE");
        IUniswapV2Factory factory = IUniswapV2Factory(vm.envAddress("FACTORY"));
        ILaunchpad launchpad = ILaunchpad(vm.envAddress("LAUNCHPAD"));
        IWETH weth = IWETH(Config.BASE_SEPOLIA_WETH);
        WingmanExecutor.Limits memory limits = WingmanExecutor.Limits({
            maxPerTrade: DemoConfig.MAX_PER_TRADE,
            dailyCap: DemoConfig.DAILY_CAP,
            minLeaderWeth: DemoConfig.MIN_LEADER_WETH,
            maxDriftBps: DemoConfig.MAX_DRIFT_BPS,
            maxPositions: DemoConfig.MAX_POSITIONS,
            exitSlippageBps: DemoConfig.EXIT_SLIPPAGE_BPS,
            takeProfitBps: DemoConfig.TAKE_PROFIT_BPS,
            stopLossBps: DemoConfig.STOP_LOSS_BPS
        });

        vm.startBroadcast();
        executor = new WingmanExecutor(
            IPayable(payable(Config.BASE_SEPOLIA_CALLBACK_PROXY)),
            reactive,
            weth,
            factory,
            launchpad,
            DemoConfig.FEE_BPS,
            limits
        );
        (bool funded,) = address(executor).call{ value: DemoConfig.EXECUTOR_FUNDING }("");
        require(funded, "executor funding failed");
        weth.deposit{ value: DemoConfig.DAILY_CAP }();
        require(weth.approve(address(executor), DemoConfig.DAILY_CAP), "WETH approve failed");
        vm.stopBroadcast();

        console.log("Put this in .env:");
        console.log("EXECUTOR=%s", address(executor));
    }
}
