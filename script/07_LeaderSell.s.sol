// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Script } from "forge-std/Script.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { Config } from "./Config.sol";
import { Rehearsal } from "./Rehearsal.sol";
import { WingmanExecutor } from "../src/WingmanExecutor.sol";
import { PoolPrice } from "../src/libraries/PoolPrice.sol";
import { V2Router } from "../src/demo/V2Router.sol";
import { IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";
import { IWingmanExecutor } from "../src/interfaces/IWingmanExecutor.sol";

/// @title LeaderSell — step 07, leader account, Base Sepolia
/// @notice The leader sells all of TOKEN through the demo router; WingmanReactive sees the leader's Transfer and the
///         executor sells our position. As step 06 does for the buy, forge's simulation first rehearses the exit on
///         the fork: the executor gets the exit the way the callback proxy would deliver it, with WingmanReactive's
///         benchmark, the pool as estimated after the leader's sale (PoolPrice.afterSale, from the reserves just
///         before the sell, which WingmanReactive holds if it saw every Sync), and the script reverts, so nothing is
///         sent, unless the verdict is Exited. Run it once `trace.sh --status` shows WingmanReactive tracking TOKEN: a
///         sell before that is not followed.
contract LeaderSell is Script {
    function run() external returns (IWingmanExecutor.Status status, uint256 callbackGas) {
        require(block.chainid == Config.BASE_SEPOLIA_CHAIN_ID, "run with --rpc-url base_sepolia");
        address leader = vm.envAddress("LEADER");
        V2Router router = V2Router(payable(vm.envAddress("ROUTER")));
        address token = vm.envAddress("TOKEN");
        WingmanExecutor executor = WingmanExecutor(payable(vm.envAddress("EXECUTOR")));
        address reactive = vm.envAddress("REACTIVE");
        IUniswapV2Pair pool = IUniswapV2Pair(executor.FACTORY().getPair(token, address(executor.WETH())));
        // forge-lint: disable-next-line(unused-return) -- blockTimestampLast is not needed
        (uint112 reserve0, uint112 reserve1,) = pool.getReserves();
        // The router sells the leader's whole balance: the amount in the leader's Transfer.
        bool wethIs0 = PoolPrice.wethIsToken0(address(executor.WETH()), token);
        (uint112 wethReserve, uint112 tokenReserve) = PoolPrice.sides(reserve0, reserve1, wethIs0);
        (uint112 wethAfter, uint112 tokenAfter) =
            PoolPrice.afterSale(wethReserve, tokenReserve, IERC20(token).balanceOf(leader));
        (uint112 bench0, uint112 bench1) = PoolPrice.inPoolOrder(wethAfter, tokenAfter, wethIs0);

        vm.recordLogs();
        vm.startBroadcast();
        // An unlimited allowance is safe: the router only ever pulls tokens from its own caller.
        IERC20(token).approve(address(router), type(uint256).max);
        // No minimum output: the demo leader needs no protection on testnet. DemoMarket.t.sol covers minOut.
        router.sell(token, 0);
        vm.stopBroadcast();
        IWingmanExecutor.Exit memory exit = _leaderExit(vm.getRecordedLogs(), token, leader, bench0, bench1);

        // The rehearsal: a local call only, after the broadcast has stopped.
        vm.recordLogs();
        vm.prank(Config.BASE_SEPOLIA_CALLBACK_PROXY);
        uint256 gasBefore = gasleft();
        executor.onExit(reactive, exit);
        callbackGas = gasBefore - gasleft();
        status = Rehearsal.handledStatus(vm.getRecordedLogs(), address(executor));
        if (status != IWingmanExecutor.Status.Exited) {
            revert(string.concat("rehearsal: exit would be ", Rehearsal.statusName(status)));
        }

        console.log("Rehearsal on the fork: Exited, callback gas %s", callbackGas);
        console.log("Once the sell is mined: bash script/trace.sh <its transaction hash>");
    }

    /// @dev The exit WingmanReactive asks for on the leader's Transfer of TOKEN. A simulated sell has no transaction
    ///      hash yet, so txHash stays zero; the eventId hashes the log, so each sell gets its own.
    function _leaderExit(Vm.Log[] memory logs, address token, address leader, uint112 reserve0, uint112 reserve1)
        private
        pure
        returns (IWingmanExecutor.Exit memory)
    {
        bytes32 sender = bytes32(uint256(uint160(leader)));
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory entry = logs[i];
            if (entry.emitter != token || entry.topics.length != 3) continue;
            if (entry.topics[0] != IERC20.Transfer.selector || entry.topics[1] != sender) continue;
            return IWingmanExecutor.Exit({
                eventId: keccak256(abi.encode(entry.emitter, entry.topics, entry.data)),
                txHash: bytes32(0),
                logIndex: 0,
                token: token,
                reserve0: reserve0,
                reserve1: reserve1,
                kind: IWingmanExecutor.ExitKind.LeaderExit
            });
        }
        revert("rehearsal: this sell is not from LEADER; run it with --account leader");
    }
}
