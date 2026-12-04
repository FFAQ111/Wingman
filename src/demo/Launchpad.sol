// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { ILaunchpad } from "../interfaces/ILaunchpad.sol";
import { IUniswapV2Factory, IUniswapV2Pair } from "../interfaces/IUniswapV2.sol";
import { IWETH } from "../interfaces/IWETH.sol";
import { MemeToken } from "./MemeToken.sol";

/// @title Launchpad
/// @notice Issues MemeTokens and opens their WETH market in one call. WingmanExecutor buys only tokens that a
///         whitelisted launchpad reports in isLaunched, so it never buys a token whose code could block selling.
contract Launchpad is ILaunchpad {
    uint256 public constant SUPPLY = 1_000_000_000e18;
    /// @notice Smallest ETH a launch accepts, so no pair opens empty or with dust liquidity.
    uint256 public constant MIN_ETH = 0.001 ether;

    IUniswapV2Factory public immutable factory;
    IWETH public immutable weth;
    mapping(address token => bool) public isLaunched;

    error BelowMinEth();

    constructor(IUniswapV2Factory factory_, IWETH weth_) {
        factory = factory_;
        weth = weth_;
    }

    /// @notice Deploys a token and puts its whole supply, plus the ETH sent as WETH, into a new V2 pair.
    ///         The pair has no LP shares, so this liquidity can never be withdrawn.
    function launch(string calldata name, string calldata symbol)
        external
        payable
        returns (address token, address pair)
    {
        require(msg.value >= MIN_ETH, BelowMinEth());
        token = address(new MemeToken(name, symbol, SUPPLY));
        pair = factory.createPair(token, address(weth));
        isLaunched[token] = true;

        MemeToken(token).transfer(pair, SUPPLY);
        weth.deposit{ value: msg.value }();
        weth.transfer(pair, msg.value);
        IUniswapV2Pair(pair).sync();
    }
}
