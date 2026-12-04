// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { ERC20 } from "../../src/demo/ERC20.sol";
import { IWETH } from "../../src/interfaces/IWETH.sol";

/// @notice Stand-in for WETH9 in tests. On Base Sepolia the demo uses the real predeploy instead.
contract WETH is ERC20("Wrapped Ether", "WETH"), IWETH {
    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }
}
