// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @title PoolPrice
/// @notice The price math WingmanReactive (on Lasna) and WingmanExecutor (on the trading chain) share, so both sides
///         compute a pool's price the same way and agree on when it has reached a line: a take profit or stop loss
///         that WingmanReactive requests is checked on arrival with this same code.
///         Prices are UQ112x112, Uniswap V2's price format: WETH per smallest token unit, times 2^112. Reserves are
///         the uint112 values a V2 pool reports.
library PoolPrice {
    uint256 internal constant Q112 = 2 ** 112;

    /// @notice The pool's price from its reserves. A pool with no tokens prices them at the highest value rather than
    ///         dividing by zero; a real V2 pool never empties either side.
    function spot(uint256 wethReserve, uint256 tokenReserve) internal pure returns (uint256) {
        if (tokenReserve == 0) return type(uint256).max;
        return wethReserve * Q112 / tokenReserve;
    }

    /// @notice Whether `price` has reached a take-profit line (or a leader exit's estimate): at the line counts.
    function atOrAbove(uint256 price, uint256 line) internal pure returns (bool) {
        return price >= line;
    }

    /// @notice Whether `price` has reached a stop-loss line: at the line counts.
    function atOrBelow(uint256 price, uint256 line) internal pure returns (bool) {
        return price <= line;
    }

    /// @notice A V2 pair sorts its tokens by address, so WETH is token0 exactly when its address is the lower one.
    function wethIsToken0(address weth, address token) internal pure returns (bool) {
        return weth < token;
    }

    /// @notice A pool's reserves, in the pool's order, as (WETH, token).
    function sides(uint256 reserve0, uint256 reserve1, bool wethIs0)
        internal
        pure
        returns (uint256 wethReserve, uint256 tokenReserve)
    {
        (wethReserve, tokenReserve) = wethIs0 ? (reserve0, reserve1) : (reserve1, reserve0);
    }

    /// @notice (WETH, token) reserves put back in the pool's order, as Sync and the exit payload carry them.
    function inPoolOrder(uint112 wethReserve, uint112 tokenReserve, bool wethIs0)
        internal
        pure
        returns (uint112 reserve0, uint112 reserve1)
    {
        (reserve0, reserve1) = wethIs0 ? (wethReserve, tokenReserve) : (tokenReserve, wethReserve);
    }

    /// @notice The pool after `tokensIn` (more than zero) are sold into it, by the constant product without the swap
    ///         fee. The fee stays in the pool, so a real sale leaves at least this much WETH: a floor measured
    ///         against this estimate can only be looser than one measured against the real sale. No sale can push a
    ///         V2 reserve past uint112, so the amount and the result are capped there, and the WETH side is at least
    ///         1 so that the estimate is never mistaken for "no benchmark" (zero reserves).
    function afterSale(uint112 wethReserve, uint112 tokenReserve, uint256 tokensIn)
        internal
        pure
        returns (uint112 wethAfter, uint112 tokenAfter)
    {
        uint256 cap = type(uint112).max;
        uint256 tokens = uint256(tokenReserve) + (tokensIn < cap ? tokensIn : cap);
        if (tokens > cap) tokens = cap;
        // At most wethReserve, since tokens >= tokenReserve: it fits in uint112.
        uint256 weth = tokens == 0 ? 0 : uint256(wethReserve) * tokenReserve / tokens;
        // forge-lint: disable-next-line(unsafe-typecast) -- weth <= wethReserve, a uint112
        wethAfter = weth == 0 ? 1 : uint112(weth);
        // forge-lint: disable-next-line(unsafe-typecast) -- capped at type(uint112).max above
        tokenAfter = uint112(tokens);
    }
}
