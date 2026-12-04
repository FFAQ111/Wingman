// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IUniswapV2Pair } from "../../src/interfaces/IUniswapV2.sol";

/// @notice Poses as a V2 pool on Base Sepolia: emits the pair's Swap event, with the caller as its sender, and its
///         Sync event. Any contract can emit a Swap naming the leader, and WingmanReactive sees only the event.
contract SwapEmitter {
    function emitSwap(uint256 amount0In, uint256 amount1In, uint256 amount0Out, uint256 amount1Out, address to)
        external
    {
        emit IUniswapV2Pair.Swap(msg.sender, amount0In, amount1In, amount0Out, amount1Out, to);
    }

    function emitSync(uint112 reserve0, uint112 reserve1) external {
        emit IUniswapV2Pair.Sync(reserve0, reserve1);
    }
}
