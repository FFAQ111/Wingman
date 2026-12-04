// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Script } from "forge-std/Script.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { Config } from "./Config.sol";
import { DemoConfig } from "./DemoConfig.sol";
import { V2Router } from "../src/demo/V2Router.sol";
import { IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "../src/interfaces/IWingmanExecutor.sol";

/// @title LeaderBuy — step 06, leader account, Base Sepolia
/// @notice The leader buys TOKEN through the demo router; WingmanReactive sees the Swap and the executor copies it.
///         Before forge broadcasts anything, its simulation rehearses the copy on the fork: the leader's Swap goes to
///         the executor as the callback proxy would deliver it, and the script reverts, so nothing is sent, unless the
///         executor's verdict is Bought. The rehearsal sees only Base Sepolia; check Lasna with `trace.sh --status`.
contract LeaderBuy is Script {
    function run() external returns (IWingmanExecutor.Status status, uint256 callbackGas) {
        require(block.chainid == Config.BASE_SEPOLIA_CHAIN_ID, "run with --rpc-url base_sepolia");
        address leader = vm.envAddress("LEADER");
        V2Router router = V2Router(payable(vm.envAddress("ROUTER")));
        address token = vm.envAddress("TOKEN");
        IWingmanExecutor executor = IWingmanExecutor(vm.envAddress("EXECUTOR"));
        address reactive = vm.envAddress("REACTIVE");

        vm.recordLogs();
        vm.startBroadcast();
        // No minimum output: the demo leader needs no protection on testnet. DemoMarket.t.sol covers minOut.
        router.buy{ value: DemoConfig.LEADER_BUY }(token, 0);
        vm.stopBroadcast();
        IWingmanExecutor.LeaderSwap memory swap = _leaderSwap(vm.getRecordedLogs(), leader);

        // The rehearsal: a local call only, after the broadcast has stopped.
        vm.recordLogs();
        vm.prank(Config.BASE_SEPOLIA_CALLBACK_PROXY);
        uint256 gasBefore = gasleft();
        executor.onLeaderSwap(reactive, swap);
        callbackGas = gasBefore - gasleft();
        status = _handledStatus(vm.getRecordedLogs(), address(executor));
        if (status != IWingmanExecutor.Status.Bought) {
            revert(string.concat("rehearsal: copy buy would be ", _statusName(status)));
        }

        console.log("Rehearsal on the fork: Bought, callback gas %s", callbackGas);
        console.log("Once the buy is mined: bash script/trace.sh <its transaction hash>");
    }

    /// @dev The Swap that paid the leader, as WingmanReactive turns it into a LeaderSwap. A simulated buy has no
    ///      transaction hash yet, so txHash stays zero; the eventId hashes the log, so each buy gets its own.
    function _leaderSwap(Vm.Log[] memory logs, address leader)
        private
        pure
        returns (IWingmanExecutor.LeaderSwap memory)
    {
        bytes32 paidTo = bytes32(uint256(uint160(leader)));
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory entry = logs[i];
            if (entry.topics.length != 3 || entry.topics[0] != IUniswapV2Pair.Swap.selector) continue;
            if (entry.topics[2] != paidTo) continue;
            (uint256 amount0In, uint256 amount1In, uint256 amount0Out, uint256 amount1Out) =
                abi.decode(entry.data, (uint256, uint256, uint256, uint256));
            return IWingmanExecutor.LeaderSwap({
                eventId: keccak256(abi.encode(entry.emitter, entry.topics, entry.data)),
                txHash: bytes32(0),
                logIndex: 0,
                pool: entry.emitter,
                leader: leader,
                amount0In: amount0In,
                amount1In: amount1In,
                amount0Out: amount0Out,
                amount1Out: amount1Out
            });
        }
        revert("rehearsal: this buy does not pay LEADER; run it with --account leader");
    }

    /// @dev The status in the executor's CallbackHandled; every callback that does not revert emits one.
    function _handledStatus(Vm.Log[] memory logs, address executor) private pure returns (IWingmanExecutor.Status) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != executor || logs[i].topics[0] != IWingmanExecutor.CallbackHandled.selector) {
                continue;
            }
            (, IWingmanExecutor.Status status) = abi.decode(logs[i].data, (uint256, IWingmanExecutor.Status));
            return status;
        }
        revert("rehearsal: the executor reported no status");
    }

    /// @dev Names in the order of IWingmanExecutor.Status, which only grows at the end.
    function _statusName(IWingmanExecutor.Status status) private pure returns (string memory) {
        string[13] memory names = [
            "Bought",
            "Duplicate",
            "NotFactoryPool",
            "NotWethPool",
            "NotLaunched",
            "NotBuy",
            "LeaderTooSmall",
            "LeaderSold",
            "Holding",
            "MaxPositions",
            "DailyCap",
            "NoFunds",
            "PriceDrift"
        ];
        return names[uint8(status)];
    }
}
