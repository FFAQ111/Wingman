// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IUniswapV2Factory } from "../interfaces/IUniswapV2.sol";
import { V2Pair } from "./V2Pair.sol";

/// @title V2Factory
/// @notice Minimal Uniswap V2 factory: one pair per token pair, found with getPair in either order. It is the
///         registry of real pools; WingmanExecutor accepts a pool only if getPair returns it.
contract V2Factory is IUniswapV2Factory {
    mapping(address tokenA => mapping(address tokenB => address pair)) public getPair;

    error PairExists();

    function createPair(address tokenA, address tokenB) external returns (address pair) {
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        require(getPair[token0][token1] == address(0), PairExists());
        pair = address(new V2Pair(token0, token1));
        getPair[token0][token1] = pair;
        getPair[token1][token0] = pair;
    }
}
