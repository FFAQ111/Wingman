// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @title DemoConfig
/// @notice The demo's own numbers, shared by the tests and the deploy scripts. Unlike Config, these are choices
///         rather than network facts; test/WingmanExecutor.t.sol checks that they still work together.
library DemoConfig {
    /// @dev Swap fee of the demo V2Pair in basis points (0.3%, as Uniswap V2), passed to WingmanExecutor.
    uint256 internal constant FEE_BPS = 30;

    // Testnet funds are tiny (market 0.005, leader 0.002, follower 0.002 ETH), so pools are shallow and every trade
    // is a few percent of one. After the leader's buy our average price is above the leader's by roughly
    // (leader buy + copy buy) / pool WETH.

    /// @dev WETH side of each launched pool: market can open two and still pay gas. Launchpad.MIN_ETH is 0.001.
    uint256 internal constant POOL_ETH = 0.002 ether;
    /// @dev One leader buy: 2.5% of the pool.
    uint256 internal constant LEADER_BUY = 0.00005 ether;
    /// @dev Copy size cap, 2% of the pool; a demo copy buy is min(LEADER_BUY, this) = this.
    uint256 internal constant MAX_PER_TRADE = 0.00004 ether;
    /// @dev Ten copy buys a day.
    uint256 internal constant DAILY_CAP = 0.0004 ether;
    /// @dev Below every demo leader buy, so only smaller (or faked dust) buys are ignored.
    uint256 internal constant MIN_LEADER_WETH = 0.00003 ether;
    /// @dev Enough for the demo's runs. Positions do not close until the exit step exists, so raise it with setLimits
    ///      before more trial runs.
    uint256 internal constant MAX_POSITIONS = 3;
    /// @dev From test_demoNumbers_copyBuyIsBoughtWithRoomToSpare: the demo copy buy pays about 449 bps more per token
    ///      than the leader, and 1000 leaves 500+ bps for one more small trade landing first. A leader buy of 10% of
    ///      the pool (about 1200 bps) is refused as PriceDrift.
    uint256 internal constant MAX_DRIFT_BPS = 1000;
}
