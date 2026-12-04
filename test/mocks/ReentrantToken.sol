// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IUniswapV2Pair } from "../../src/interfaces/IUniswapV2.sol";

/// @notice Token whose transfer calls back into a pair, to show that V2Pair cannot be reentered.
contract ReentrantToken {
    mapping(address account => uint256) public balanceOf;
    IUniswapV2Pair public pair;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setPair(IUniswapV2Pair pair_) external {
        pair = pair_;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        pair.sync();
        return true;
    }
}
