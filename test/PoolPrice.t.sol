// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Test } from "forge-std/Test.sol";
import { PoolPrice } from "../src/libraries/PoolPrice.sol";

/// @notice The price math WingmanReactive and the executor share: the same formula and the same boundary on both
///         sides, so a price that reaches a line on Lasna also reaches it on arrival.
contract PoolPriceTest is Test {
    uint256 internal constant MAX112 = type(uint112).max;

    function test_spot_isWethPerTokenUnitTimes2To112() public pure {
        assertEq(PoolPrice.spot(1e15, 1e27), uint256(1e15) * 2 ** 112 / 1e27);
    }

    /// A pool with no tokens left prices them infinitely high instead of dividing by zero; one with no WETH, at zero.
    function test_spot_withNoTokensIsTheHighestPrice() public pure {
        assertEq(PoolPrice.spot(1, 0), type(uint256).max);
        assertEq(PoolPrice.spot(0, 5), 0);
    }

    /// A price exactly at a line has reached it, for take profit and stop loss alike.
    function test_lines_countTheBoundaryAsReached() public pure {
        assertTrue(PoolPrice.atOrAbove(5, 5));
        assertTrue(PoolPrice.atOrBelow(5, 5));
        assertFalse(PoolPrice.atOrAbove(4, 5));
        assertFalse(PoolPrice.atOrBelow(6, 5));
    }

    function test_sides_andPoolOrder_roundTrip() public pure {
        (uint256 weth, uint256 token) = PoolPrice.sides(7, 9, true);
        assertEq(weth, 7);
        assertEq(token, 9);
        (weth, token) = PoolPrice.sides(7, 9, false);
        assertEq(weth, 9);
        assertEq(token, 7);
        (uint112 reserve0, uint112 reserve1) = PoolPrice.inPoolOrder(7, 9, false);
        assertEq(reserve0, 9);
        assertEq(reserve1, 7);
        (reserve0, reserve1) = PoolPrice.inPoolOrder(7, 9, true);
        assertEq(reserve0, 7);
        assertEq(reserve1, 9);
    }

    function test_afterSale_isTheConstantProductWithoutFee() public pure {
        (uint112 wethAfter, uint112 tokenAfter) = PoolPrice.afterSale(1e15, 1e27, 1e26);
        assertEq(wethAfter, uint256(1e15) * 1e27 / 11e26);
        assertEq(tokenAfter, 11e26);
    }

    /// The fee stays in the pool, so a real Uniswap V2 sale (0.3% fee) leaves at least the WETH the estimate does:
    /// the estimate only ever loosens a floor built on it.
    function testFuzz_afterSale_neverAboveARealV2Sale(uint112 w, uint112 t, uint112 x) public pure {
        uint256 weth = bound(w, 1e6, 1e30);
        uint256 tokens = bound(t, 1e6, 2 ** 100);
        uint256 sold = bound(x, 1, 2 ** 100);
        uint256 out = sold * 997 * weth / (tokens * 1000 + sold * 997);

        (uint112 wethAfter, uint112 tokenAfter) = PoolPrice.afterSale(uint112(weth), uint112(tokens), sold);
        assertLe(wethAfter, weth - out, "never more WETH left than a real sale leaves");
        assertEq(tokenAfter, tokens + sold);
    }

    /// No sale can push a V2 reserve past uint112, so a larger amount (an ERC-20 can report any) is capped there.
    function test_afterSale_capsAnOversizedSale() public pure {
        (uint112 wethAfter, uint112 tokenAfter) = PoolPrice.afterSale(1e15, 1e27, type(uint256).max);
        assertEq(tokenAfter, MAX112);
        assertEq(wethAfter, 1e15 * 1e27 / MAX112);
    }

    /// Without reserves to start from the estimate keeps one wei of WETH: a benchmark that is never zero, and that
    /// sets no real floor.
    function test_afterSale_withoutReservesIsAnEmptyBenchmark() public pure {
        (uint112 wethAfter, uint112 tokenAfter) = PoolPrice.afterSale(0, 0, 5e24);
        assertEq(wethAfter, 1);
        assertEq(tokenAfter, 5e24);
    }
}
