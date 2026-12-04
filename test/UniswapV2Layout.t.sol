// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";

/// @notice Pins the event layout in IUniswapV2 to Uniswap V2 on mainnet. WingmanReactive subscribes with these
///         declarations (`.selector`, recipient in topic2), so while this test passes, the same subscriptions
///         match real V2 pools after the move to mainnet.
contract UniswapV2LayoutTest is Test {
    /// @dev Values copied from logs of the mainnet USDC/WETH pair 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc, e.g.
    ///      https://etherscan.io/tx/0x8104f24ae424196ece1e91abfebc04f4b0203f2f48e94e9b404b7a2032d86a53#eventlog
    ///      (checked 2026-12-04): Swap topics are [topic0, sender = Router02, to = the trader]; Sync has topic0 only.
    bytes32 internal constant MAINNET_SWAP_TOPIC0 = 0xd78ad95fa46c994b6551d0da85fc275fe613ce37657fb8d5e3d130840159d822;
    bytes32 internal constant MAINNET_SYNC_TOPIC0 = 0x1c411e9a96e071241c2f21f7726b17ae89e3cab4c78be50e062b03a9fffbbad1;

    function test_eventLayoutMatchesMainnet() public {
        assertEq(IUniswapV2Pair.Swap.selector, MAINNET_SWAP_TOPIC0, "Swap topic0");
        assertEq(IUniswapV2Pair.Sync.selector, MAINNET_SYNC_TOPIC0, "Sync topic0");

        address sender = makeAddr("sender");
        address to = makeAddr("to");
        vm.recordLogs();
        emit IUniswapV2Pair.Swap(sender, 1, 2, 3, 4, to);
        emit IUniswapV2Pair.Sync(5, 6);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(logs[0].topics.length, 3, "Swap indexes exactly sender and to");
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(sender))), "Swap sender is topic1");
        assertEq(logs[0].topics[2], bytes32(uint256(uint160(to))), "Swap recipient is topic2");
        assertEq(logs[1].topics.length, 1, "Sync indexes nothing");
    }

    /// @dev ERC-20 Transfer: keccak256("Transfer(address,address,uint256)"), with the sender in topic1
    ///      (https://eips.ethereum.org/EIPS/eip-20). WingmanReactive follows the leader's exits by topic1.
    bytes32 internal constant ERC20_TRANSFER_TOPIC0 =
        0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef;

    function test_erc20TransferLayoutMatchesTheStandard() public {
        assertEq(IERC20.Transfer.selector, ERC20_TRANSFER_TOPIC0, "Transfer topic0");
        address from = makeAddr("from");
        address to = makeAddr("to");
        vm.recordLogs();
        emit IERC20.Transfer(from, to, 5);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs[0].topics.length, 3, "Transfer indexes exactly from and to");
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(from))), "sender is topic1");
        assertEq(logs[0].data, abi.encode(uint256(5)), "the amount is the only data word");
    }
}
