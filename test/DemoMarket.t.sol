// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Test, stdError } from "forge-std/Test.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";
import { Launchpad } from "../src/demo/Launchpad.sol";
import { MemeToken } from "../src/demo/MemeToken.sol";
import { V2Factory } from "../src/demo/V2Factory.sol";
import { V2Pair } from "../src/demo/V2Pair.sol";
import { V2Router } from "../src/demo/V2Router.sol";
import { ReentrantToken } from "./mocks/ReentrantToken.sol";
import { WETH } from "./mocks/WETH.sol";

/// @notice The testnet market that the leader trades on: MemeToken, Launchpad and a minimal Uniswap V2 clone.
contract DemoMarketTest is Test {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal market = makeAddr("market");
    address internal leader = makeAddr("leader");

    WETH internal weth;
    V2Factory internal factory;
    Launchpad internal launchpad;
    V2Router internal router;

    function setUp() public {
        weth = new WETH();
        factory = new V2Factory();
        launchpad = new Launchpad(factory, weth);
        router = new V2Router(factory, weth);
    }

    // ---------------------------------------------------------------- MemeToken

    function test_memeToken_mintsSupplyToDeployer() public {
        MemeToken token = new MemeToken("Meme", "MEME", 1000);

        assertEq(token.name(), "Meme");
        assertEq(token.symbol(), "MEME");
        assertEq(token.decimals(), 18);
        assertEq(token.totalSupply(), 1000);
        assertEq(token.balanceOf(address(this)), 1000);
    }

    /// @dev WingmanReactive detects the leader moving tokens out by the sender in topic1 of Transfer.
    function test_memeToken_transferEmitsSenderAsTopic1() public {
        MemeToken token = new MemeToken("Meme", "MEME", 1000);

        vm.expectEmit(address(token));
        emit IERC20.Transfer(address(this), alice, 300);
        token.transfer(alice, 300);

        assertEq(token.balanceOf(address(this)), 700);
        assertEq(token.balanceOf(alice), 300);
    }

    function test_memeToken_transferFromSpendsAllowance() public {
        MemeToken token = new MemeToken("Meme", "MEME", 1000);
        token.approve(alice, 400);

        vm.prank(alice);
        token.transferFrom(address(this), bob, 300);

        assertEq(token.balanceOf(bob), 300);
        assertEq(token.allowance(address(this), alice), 100);
    }

    function test_memeToken_transferFromRevertsOverAllowance() public {
        MemeToken token = new MemeToken("Meme", "MEME", 1000);
        token.approve(alice, 400);

        vm.prank(alice);
        vm.expectRevert(stdError.arithmeticError);
        token.transferFrom(address(this), bob, 401);
    }

    // ---------------------------------------------------------------- V2Factory

    function test_factory_createPairRegistersBothOrders() public {
        address low = address(0x1000);
        address high = address(0x2000);

        address pair = factory.createPair(high, low);

        assertEq(factory.getPair(high, low), pair);
        assertEq(factory.getPair(low, high), pair);
        assertEq(IUniswapV2Pair(pair).token0(), low, "token0 is the lower address");
        assertEq(IUniswapV2Pair(pair).token1(), high);
    }

    function test_factory_createPairRevertsWhenPairExists() public {
        factory.createPair(address(0x1000), address(0x2000));

        vm.expectRevert(V2Factory.PairExists.selector);
        factory.createPair(address(0x2000), address(0x1000));
    }

    // ---------------------------------------------------------------- V2Pair

    function test_pair_syncSetsReservesToBalances() public {
        (IUniswapV2Pair pair, MemeToken token0, MemeToken token1) = _newPair();
        token0.transfer(address(pair), 1000);
        token1.transfer(address(pair), 50);

        vm.expectEmit(address(pair));
        emit IUniswapV2Pair.Sync(1000, 50);
        pair.sync();

        (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast) = pair.getReserves();
        assertEq(reserve0, 1000);
        assertEq(reserve1, 50);
        assertEq(blockTimestampLast, block.timestamp);
    }

    function test_pair_swapPaysOutAtV2Price() public {
        (IUniswapV2Pair pair, MemeToken token0, MemeToken token1) = _pairWithLiquidity(1_000_000e18, 10e18);
        uint256 amountOut = _v2AmountOut(1e18, 10e18, 1_000_000e18);

        token1.transfer(address(pair), 1e18);
        pair.swap(amountOut, 0, alice, "");

        assertEq(token0.balanceOf(alice), amountOut);
        (uint112 reserve0, uint112 reserve1,) = pair.getReserves();
        assertEq(reserve0, 1_000_000e18 - amountOut);
        assertEq(reserve1, 11e18);
    }

    function test_pair_swapEmitsAmountsAndRecipient() public {
        (IUniswapV2Pair pair,, MemeToken token1) = _pairWithLiquidity(1_000_000e18, 10e18);
        uint256 amountOut = _v2AmountOut(1e18, 10e18, 1_000_000e18);
        token1.transfer(address(pair), 1e18);

        vm.expectEmit(address(pair));
        emit IUniswapV2Pair.Swap(address(this), 0, 1e18, amountOut, 0, alice);
        pair.swap(amountOut, 0, alice, "");
    }

    /// @dev One wei above the V2 formula breaks x * y >= k after the 0.3% fee, so the fee is exactly V2's.
    function test_pair_swapRevertsAboveV2Price() public {
        (IUniswapV2Pair pair,, MemeToken token1) = _pairWithLiquidity(1_000_000e18, 10e18);
        uint256 amountOut = _v2AmountOut(1e18, 10e18, 1_000_000e18);
        token1.transfer(address(pair), 1e18);

        vm.expectRevert(V2Pair.K.selector);
        pair.swap(amountOut + 1, 0, alice, "");
    }

    function test_pair_swapRevertsWithoutOutput() public {
        (IUniswapV2Pair pair,, MemeToken token1) = _pairWithLiquidity(1_000_000e18, 10e18);
        token1.transfer(address(pair), 1e18);

        vm.expectRevert(V2Pair.InsufficientOutputAmount.selector);
        pair.swap(0, 0, alice, "");
    }

    /// @dev As in Uniswap V2: a token that calls back into the pair while being paid out cannot reenter it.
    function test_pair_swapCannotBeReentered() public {
        ReentrantToken reentrant = new ReentrantToken();
        MemeToken other = new MemeToken("B", "B", 1e30);
        IUniswapV2Pair pair = IUniswapV2Pair(factory.createPair(address(reentrant), address(other)));
        reentrant.setPair(pair);
        reentrant.mint(address(pair), 1000e18);
        other.transfer(address(pair), 1000e18);
        pair.sync();

        other.transfer(address(pair), 10e18);
        uint256 out = 1e18;
        (uint256 amount0Out, uint256 amount1Out) =
            pair.token0() == address(reentrant) ? (out, uint256(0)) : (uint256(0), out);
        vm.expectRevert(V2Pair.Locked.selector);
        pair.swap(amount0Out, amount1Out, alice, "");
    }

    // ---------------------------------------------------------------- Launchpad

    function test_launch_putsWholeSupplyAndEthIntoPair() public {
        (address token, address pair) = _launch(0.01 ether);

        assertEq(factory.getPair(token, address(weth)), pair);
        assertEq(IERC20(token).totalSupply(), launchpad.SUPPLY());
        (uint256 tokenReserve, uint256 wethReserve) = _reserves(pair, token);
        assertEq(tokenReserve, launchpad.SUPPLY());
        assertEq(wethReserve, 0.01 ether);
    }

    /// @dev The whitelist is by issuer: the same code deployed by someone else does not count.
    function test_launch_marksOnlyTokensItIssued() public {
        (address token,) = _launch(0.01 ether);
        MemeToken lookalike = new MemeToken("Meme", "MEME", 1_000_000_000e18);

        assertTrue(launchpad.isLaunched(token));
        assertFalse(launchpad.isLaunched(address(lookalike)));
    }

    function test_launch_requiresMinEth() public {
        uint256 minEth = launchpad.MIN_ETH();

        hoax(market, minEth);
        vm.expectRevert(Launchpad.BelowMinEth.selector);
        launchpad.launch{ value: minEth - 1 }("Meme", "MEME");

        (address token,) = _launch(minEth);
        assertTrue(launchpad.isLaunched(token));
    }

    // ---------------------------------------------------------------- V2Router

    /// @dev Which side of a pair WETH is on depends on the addresses; on Base Sepolia both cases happen.
    function test_router_buyWithWethAsToken0() public {
        _useWethAt(address(0x1000));
        (address token, address pair) = _launch(0.01 ether);
        assertEq(IUniswapV2Pair(pair).token0(), address(weth));

        hoax(leader, 0.001 ether);
        uint256 amountOut = router.buy{ value: 0.001 ether }(token);

        assertEq(amountOut, _v2AmountOut(0.001 ether, 0.01 ether, launchpad.SUPPLY()));
        assertEq(IERC20(token).balanceOf(leader), amountOut);
    }

    function test_router_buyWithWethAsToken1() public {
        _useWethAt(address(type(uint160).max));
        (address token, address pair) = _launch(0.01 ether);
        assertEq(IUniswapV2Pair(pair).token1(), address(weth));

        hoax(leader, 0.001 ether);
        uint256 amountOut = router.buy{ value: 0.001 ether }(token);

        assertEq(amountOut, _v2AmountOut(0.001 ether, 0.01 ether, launchpad.SUPPLY()));
        assertEq(IERC20(token).balanceOf(leader), amountOut);
    }

    /// @dev A native-ETH buy still shows up on-chain as a Swap whose recipient (topic2) is the leader and whose
    ///      input is the WETH paid. This is what WingmanReactive listens for.
    function test_router_buyNamesBuyerAsSwapRecipient() public {
        (address token, address pair) = _launch(0.01 ether);
        uint256 amountOut = _v2AmountOut(0.001 ether, 0.01 ether, launchpad.SUPPLY());

        vm.expectEmit(address(pair));
        if (address(weth) < token) emit IUniswapV2Pair.Swap(address(router), 0.001 ether, 0, 0, amountOut, leader);
        else emit IUniswapV2Pair.Swap(address(router), 0, 0.001 ether, amountOut, 0, leader);
        hoax(leader, 0.001 ether);
        router.buy{ value: 0.001 ether }(token);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Rebuilds the market around a WETH at a chosen address, to control which side of each pair it is on.
    function _useWethAt(address at) internal {
        deployCodeTo("WETH.sol:WETH", at);
        weth = WETH(at);
        launchpad = new Launchpad(factory, weth);
        router = new V2Router(factory, weth);
    }

    function _launch(uint256 liquidity) internal returns (address token, address pair) {
        hoax(market, liquidity);
        (token, pair) = launchpad.launch{ value: liquidity }("Meme", "MEME");
    }

    function _reserves(address pair, address token) internal view returns (uint256 tokenReserve, uint256 wethReserve) {
        (uint112 reserve0, uint112 reserve1,) = IUniswapV2Pair(pair).getReserves();
        (tokenReserve, wethReserve) = token < address(weth) ? (reserve0, reserve1) : (reserve1, reserve0);
    }

    function _newPair() internal returns (IUniswapV2Pair pair, MemeToken token0, MemeToken token1) {
        MemeToken a = new MemeToken("A", "A", 1e30);
        MemeToken b = new MemeToken("B", "B", 1e30);
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        pair = IUniswapV2Pair(factory.createPair(address(a), address(b)));
    }

    function _pairWithLiquidity(uint256 reserve0, uint256 reserve1)
        internal
        returns (IUniswapV2Pair pair, MemeToken token0, MemeToken token1)
    {
        (pair, token0, token1) = _newPair();
        token0.transfer(address(pair), reserve0);
        token1.transfer(address(pair), reserve1);
        pair.sync();
    }

    /// @dev Uniswap V2's getAmountOut: the largest output that keeps x * y >= k after the 0.3% input fee.
    function _v2AmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        uint256 amountInWithFee = amountIn * 997;
        return amountInWithFee * reserveOut / (reserveIn * 1000 + amountInWithFee);
    }
}
