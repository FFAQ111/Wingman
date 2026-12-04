// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

// Contracts that pose as pools. Anyone can emit a Swap naming the leader, so WingmanExecutor must survive whatever
// the emitter does when asked for token0/token1.

/// @notice Burns all the gas it is given: shows a fake pool cannot burn the callback's gas limit. The functions
///         never return, so they declare no return value; only their selectors matter.
contract GasBurnerPool {
    function token0() external pure {
        for (;;) { }
    }

    function token1() external pure {
        for (;;) { }
    }
}

/// @notice Answers with return data that does not decode to an address.
contract MalformedPool {
    /// @dev No data at all.
    function token0() external pure returns (address) {
        assembly ("memory-safe") {
            return(0, 0)
        }
    }

    /// @dev A word with its high bits set, which no address has.
    function token1() external pure returns (address) {
        assembly ("memory-safe") {
            mstore(0, not(0))
            return(0, 32)
        }
    }
}

/// @notice Keeps token0/token1 in storage, as Uniswap V2's pair does (the demo V2Pair uses immutables).
contract StoragePool {
    address public token0;
    address public token1;

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
    }
}

/// @notice A factory that reports whatever pool it is told to, for pools the demo V2Factory cannot create.
contract MockFactory {
    mapping(address tokenA => mapping(address tokenB => address pool)) public getPair;

    function setPair(address tokenA, address tokenB, address pool) external {
        getPair[tokenA][tokenB] = pool;
        getPair[tokenB][tokenA] = pool;
    }
}
