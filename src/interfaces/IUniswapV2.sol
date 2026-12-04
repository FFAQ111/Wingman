// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

// The parts of Uniswap V2 that Wingman uses, with the same signatures as Uniswap V2 core
// (https://github.com/Uniswap/v2-core/tree/master/contracts/interfaces), so the same code works with real V2 pools
// and with forks that keep them, such as PancakeSwap V2. test/UniswapV2Layout.t.sol pins the event layout to mainnet.

interface IUniswapV2Pair {
    event Swap(
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address indexed to
    );
    event Sync(uint112 reserve0, uint112 reserve1);

    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
    function sync() external;
}

interface IUniswapV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address pair);
    function createPair(address tokenA, address tokenB) external returns (address pair);
}
