// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { IUniswapV2Factory, IUniswapV2Pair } from "../interfaces/IUniswapV2.sol";
import { IWETH } from "../interfaces/IWETH.sol";

/// @title V2Router
/// @notice Lets the demo accounts buy and sell a token for native ETH in one transaction, single hop, with a minimum
///         output. It exists to produce realistic leader trades on testnet, like Uniswap's own router: a buy pays the
///         buyer directly (the Swap names the buyer as `to`), and a sell moves the seller's tokens straight into the
///         pair (the Transfer names the seller as `from`).
contract V2Router {
    IUniswapV2Factory public immutable factory;
    IWETH public immutable weth;

    error BelowMinOut();
    error NotWeth();
    error EthTransferFailed();

    constructor(IUniswapV2Factory factory_, IWETH weth_) {
        factory = factory_;
        weth = weth_;
    }

    /// @notice Only WETH sends ETH here, when a sell unwraps its output. WETH9 forwards 2,300 gas, enough for this.
    receive() external payable {
        require(msg.sender == address(weth), NotWeth());
    }

    /// @notice Buys `token` with the ETH sent; reverts if that buys less than `minOut`.
    function buy(address token, uint256 minOut) external payable returns (uint256 amountOut) {
        (IUniswapV2Pair pair, bool wethIsToken0, uint256 wethReserve, uint256 tokenReserve) = _pool(token);
        amountOut = _amountOut(msg.value, wethReserve, tokenReserve);
        require(amountOut >= minOut, BelowMinOut());

        weth.deposit{ value: msg.value }();
        weth.transfer(address(pair), msg.value);
        (uint256 amount0Out, uint256 amount1Out) = wethIsToken0 ? (uint256(0), amountOut) : (amountOut, uint256(0));
        pair.swap(amount0Out, amount1Out, msg.sender, "");
    }

    /// @notice Sells the caller's whole balance of `token` for ETH; reverts if that pays less than `minOut`. Approve
    ///         this router for the tokens first. The pair pays the WETH here and the router sends it on as ETH, so no
    ///         Swap names the seller as its recipient.
    function sell(address token, uint256 minOut) external returns (uint256 amountOut) {
        (IUniswapV2Pair pair, bool wethIsToken0, uint256 wethReserve, uint256 tokenReserve) = _pool(token);
        uint256 amountIn = IERC20(token).balanceOf(msg.sender);
        amountOut = _amountOut(amountIn, tokenReserve, wethReserve);
        require(amountOut >= minOut, BelowMinOut());

        IERC20(token).transferFrom(msg.sender, address(pair), amountIn);
        (uint256 amount0Out, uint256 amount1Out) = wethIsToken0 ? (amountOut, uint256(0)) : (uint256(0), amountOut);
        pair.swap(amount0Out, amount1Out, address(this), "");
        weth.withdraw(amountOut);
        (bool sent,) = msg.sender.call{ value: amountOut }("");
        require(sent, EthTransferFailed());
    }

    /// @dev The token's WETH pair, which side WETH is on, and both reserves.
    function _pool(address token)
        private
        view
        returns (IUniswapV2Pair pair, bool wethIsToken0, uint256 wethReserve, uint256 tokenReserve)
    {
        pair = IUniswapV2Pair(factory.getPair(token, address(weth)));
        (uint256 reserve0, uint256 reserve1,) = pair.getReserves();
        wethIsToken0 = address(weth) < token;
        (wethReserve, tokenReserve) = wethIsToken0 ? (reserve0, reserve1) : (reserve1, reserve0);
    }

    /// @dev Uniswap V2's getAmountOut with its 0.3% input fee.
    function _amountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) private pure returns (uint256) {
        uint256 amountInWithFee = amountIn * 997;
        return amountInWithFee * reserveOut / (reserveIn * 1000 + amountInWithFee);
    }
}
