// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { ERC20 } from "./ERC20.sol";

/// @title MemeToken
/// @notice Fixed-supply token issued by the Launchpad. Its code cannot stop a holder from selling, which is what
///         "issued by a whitelisted launchpad" guarantees to WingmanExecutor (no honeypots).
contract MemeToken is ERC20 {
    constructor(string memory name_, string memory symbol_, uint256 supply) ERC20(name_, symbol_) {
        _mint(msg.sender, supply);
    }
}
