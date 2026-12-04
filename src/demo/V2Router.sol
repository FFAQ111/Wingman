// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IUniswapV2Factory, IUniswapV2Pair } from "../interfaces/IUniswapV2.sol";
import { IWETH } from "../interfaces/IWETH.sol";

/// @title V2Router
/// @notice Lets the leader buy with native ETH in one transaction. Single hop and no slippage limit: it exists to
///         produce realistic leader buys on testnet, not to protect anyone's trade.
contract V2Router {
    IUniswapV2Factory public immutable factory;
    IWETH public immutable weth;

    constructor(IUniswapV2Factory factory_, IWETH weth_) {
        factory = factory_;
        weth = weth_;
    }

    /// @notice Buys `token` with the ETH sent. The pair pays the caller directly, so its Swap event names the
    ///         caller as `to`, as with Uniswap's own router.
    function buy(address token) external payable returns (uint256 amountOut) {
        IUniswapV2Pair pair = IUniswapV2Pair(factory.getPair(token, address(weth)));
        (uint256 reserve0, uint256 reserve1,) = pair.getReserves();
        bool wethIsToken0 = address(weth) < token;
        (uint256 reserveIn, uint256 reserveOut) = wethIsToken0 ? (reserve0, reserve1) : (reserve1, reserve0);
        uint256 amountInWithFee = msg.value * 997;
        amountOut = amountInWithFee * reserveOut / (reserveIn * 1000 + amountInWithFee);

        weth.deposit{ value: msg.value }();
        weth.transfer(address(pair), msg.value);
        (uint256 amount0Out, uint256 amount1Out) = wethIsToken0 ? (uint256(0), amountOut) : (amountOut, uint256(0));
        pair.swap(amount0Out, amount1Out, msg.sender, "");
    }
}
