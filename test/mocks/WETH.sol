// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { ERC20 } from "../../src/demo/ERC20.sol";
import { IWETH } from "../../src/interfaces/IWETH.sol";

/// @notice Stand-in for WETH9 in tests. On Base Sepolia the demo uses the real predeploy instead.
contract WETH is ERC20("Wrapped Ether", "WETH"), IWETH {
    event Withdrawal(address indexed src, uint256 wad);

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    /// @dev As WETH9: the ETH goes out with `transfer`, so a contract caller's `receive()` gets only 2,300 gas.
    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
        emit Withdrawal(msg.sender, amount);
        payable(msg.sender).transfer(amount);
    }
}
