// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Script } from "forge-std/Script.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { Config } from "./Config.sol";
import { DemoConfig } from "./DemoConfig.sol";
import { Rehearsal } from "./Rehearsal.sol";
import { WingmanExecutor } from "../src/WingmanExecutor.sol";
import { V2Router } from "../src/demo/V2Router.sol";
import { IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "../src/interfaces/IWingmanExecutor.sol";

/// @title MarketPump — step 08, market account, Base Sepolia
/// @notice The market buys PUMP_ETH of TOKEN, lifting its price past the take-profit line of the position the executor
///         holds; WingmanReactive sees the pool's Sync and asks the executor to take the profit. As steps 06 and 07
///         do, forge's simulation first rehearses that callback on the fork: the executor gets the take profit the way
///         the callback proxy would deliver it, with the buy's own Sync as the benchmark, and the script reverts, so
///         nothing is sent, unless the verdict is Exited. Run it once `trace.sh --status` shows WingmanReactive
///         tracking TOKEN: a pump before that is not followed.
contract MarketPump is Script {
    function run() external returns (IWingmanExecutor.Status status, uint256 callbackGas) {
        require(block.chainid == Config.BASE_SEPOLIA_CHAIN_ID, "run with --rpc-url base_sepolia");
        address leader = vm.envAddress("LEADER");
        V2Router router = V2Router(payable(vm.envAddress("ROUTER")));
        address token = vm.envAddress("TOKEN");
        WingmanExecutor executor = WingmanExecutor(payable(vm.envAddress("EXECUTOR")));
        address reactive = vm.envAddress("REACTIVE");
        address pool = executor.FACTORY().getPair(token, address(executor.WETH()));

        vm.recordLogs();
        vm.startBroadcast();
        // No minimum output: the demo market needs no protection on testnet.
        router.buy{ value: DemoConfig.PUMP_ETH }(token, 0);
        vm.stopBroadcast();
        IWingmanExecutor.Exit memory exit = _takeProfit(vm.getRecordedLogs(), token, pool, leader);

        // The rehearsal: a local call only, after the broadcast has stopped.
        vm.recordLogs();
        vm.prank(Config.BASE_SEPOLIA_CALLBACK_PROXY);
        uint256 gasBefore = gasleft();
        executor.onExit(reactive, exit);
        callbackGas = gasBefore - gasleft();
        status = Rehearsal.handledStatus(vm.getRecordedLogs(), address(executor));
        if (status != IWingmanExecutor.Status.Exited) {
            revert(string.concat("rehearsal: take profit would be ", Rehearsal.statusName(status)));
        }

        console.log("Rehearsal on the fork: Exited at take profit, callback gas %s", callbackGas);
        console.log("Once the buy is mined: bash script/trace.sh <its transaction hash>");
    }

    /// @dev The take profit WingmanReactive asks for on this buy's Sync. A buy that pays LEADER would also set off a
    ///      copy buy (refused as Holding, at a callback's cost), so it is refused here. A simulated buy has no
    ///      transaction hash yet, so txHash stays zero; the eventId hashes the log, so each pump gets its own.
    function _takeProfit(Vm.Log[] memory logs, address token, address pool, address leader)
        private
        pure
        returns (IWingmanExecutor.Exit memory)
    {
        bytes32 paidTo = bytes32(uint256(uint160(leader)));
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory entry = logs[i];
            if (
                entry.topics.length == 3 && entry.topics[0] == IUniswapV2Pair.Swap.selector && entry.topics[2] == paidTo
            ) {
                revert("rehearsal: this buy pays LEADER, which the executor would copy; run it with --account market");
            }
        }
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory entry = logs[i];
            if (entry.emitter != pool || entry.topics.length != 1 || entry.topics[0] != IUniswapV2Pair.Sync.selector) {
                continue;
            }
            (uint112 reserve0, uint112 reserve1) = abi.decode(entry.data, (uint112, uint112));
            return IWingmanExecutor.Exit({
                eventId: keccak256(abi.encode(entry.emitter, entry.topics, entry.data)),
                txHash: bytes32(0),
                logIndex: 0,
                token: token,
                reserve0: reserve0,
                reserve1: reserve1,
                kind: IWingmanExecutor.ExitKind.TakeProfit
            });
        }
        revert("rehearsal: the buy left no Sync on TOKEN's pool");
    }
}
