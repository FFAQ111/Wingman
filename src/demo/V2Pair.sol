// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { IUniswapV2Pair } from "../interfaces/IUniswapV2.sol";

/// @title V2Pair
/// @notice Minimal Uniswap V2 pair: the same swap rule (x * y must not drop after a 0.3% input fee), the same
///         events in the same order (Sync, then Swap) and the same reentrancy lock. Left out: LP shares (liquidity
///         is added by transfer + sync), flash swaps (`data` is ignored) and the price oracle.
contract V2Pair is IUniswapV2Pair {
    address public immutable token0;
    address public immutable token1;

    uint112 private reserve0;
    uint112 private reserve1;
    uint32 private blockTimestampLast;
    bool private transient locked;

    error Locked();
    error InsufficientOutputAmount();
    /// @dev The swap would lower x * y after the input fee.
    error K();

    /// @dev Uniswap V2's lock, kept in transient storage.
    modifier lock() {
        require(!locked, Locked());
        locked = true;
        _;
        locked = false;
    }

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
    }

    function getReserves() public view returns (uint112, uint112, uint32) {
        return (reserve0, reserve1, blockTimestampLast);
    }

    /// @notice As in Uniswap V2: pays out first, then treats any balance above the reserves as input.
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata) external lock {
        require(amount0Out > 0 || amount1Out > 0, InsufficientOutputAmount());
        (uint112 _reserve0, uint112 _reserve1,) = getReserves();

        if (amount0Out > 0) IERC20(token0).transfer(to, amount0Out);
        if (amount1Out > 0) IERC20(token1).transfer(to, amount1Out);
        uint256 balance0 = IERC20(token0).balanceOf(address(this));
        uint256 balance1 = IERC20(token1).balanceOf(address(this));

        uint256 amount0In = balance0 > _reserve0 - amount0Out ? balance0 - (_reserve0 - amount0Out) : 0;
        uint256 amount1In = balance1 > _reserve1 - amount1Out ? balance1 - (_reserve1 - amount1Out) : 0;
        uint256 balance0Adjusted = balance0 * 1000 - amount0In * 3;
        uint256 balance1Adjusted = balance1 * 1000 - amount1In * 3;
        require(balance0Adjusted * balance1Adjusted >= uint256(_reserve0) * _reserve1 * 1000 ** 2, K());

        _update(balance0, balance1);
        emit Swap(msg.sender, amount0In, amount1In, amount0Out, amount1Out, to);
    }

    /// @notice Sets the reserves to the current balances.
    function sync() external lock {
        _update(IERC20(token0).balanceOf(address(this)), IERC20(token1).balanceOf(address(this)));
    }

    /// @dev No uint112 overflow check: demo balances are bounded by fixed token supplies far below 2^112.
    function _update(uint256 balance0, uint256 balance1) private {
        reserve0 = uint112(balance0);
        reserve1 = uint112(balance1);
        blockTimestampLast = uint32(block.timestamp);
        emit Sync(reserve0, reserve1);
    }
}
