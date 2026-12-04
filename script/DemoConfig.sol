// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @title DemoConfig
/// @notice The demo's own numbers, shared by the tests and the deploy scripts. Unlike Config, these are choices
///         rather than network facts; test/WingmanExecutor.t.sol checks that they still work together.
library DemoConfig {
    /// @dev Swap fee of the demo V2Pair in basis points (0.3%, as Uniswap V2), passed to WingmanExecutor.
    uint256 internal constant FEE_BPS = 30;

    // Testnet funds after the 2026-12-04 faucet run: market 0.03, follower 0.035 ETH + 2 lREACT, leader 0.01 ETH.
    // Pools stay shallow, so every trade is a few percent of one. After the leader's buy our average price is above
    // the leader's by roughly (leader buy + copy buy) / pool WETH.

    /// @dev WETH side of each launched pool: Launchpad.MIN_ETH, the smallest launch. market can open about 29.
    uint256 internal constant POOL_ETH = 0.001 ether;
    /// @dev One leader buy: 2.5% of the pool.
    uint256 internal constant LEADER_BUY = 0.000025 ether;
    /// @dev Copy size cap, 2% of the pool; a demo copy buy is min(LEADER_BUY, this) = this.
    uint256 internal constant MAX_PER_TRADE = 0.00002 ether;
    /// @dev Ten copy buys a day.
    uint256 internal constant DAILY_CAP = 0.0002 ether;
    /// @dev Below every demo leader buy, so only smaller (or faked dust) buys are ignored.
    uint256 internal constant MIN_LEADER_WETH = 0.000015 ether;
    /// @dev One position per trial run (each run launches a new token). Positions do not close until the exit step
    ///      exists, so raise it with setLimits before a sixth run.
    uint256 internal constant MAX_POSITIONS = 5;
    /// @dev From test_demoNumbers_copyBuyIsBoughtWithRoomToSpare: the demo copy buy pays about 449 bps more per token
    ///      than the leader, and 1000 leaves 500+ bps for one more small trade landing first. A leader buy of 10% of
    ///      the pool (about 1200 bps) is refused as PriceDrift.
    uint256 internal constant MAX_DRIFT_BPS = 1000;

    // Fees: (gas used + extraGas) * max(tx.gasprice, basefee) * coefficient / 1000, charged even on failure
    // (CallbackProxy._callback and SystemContract.trigger in system-smart-contracts; dev.reactive.network/economy).
    // Inputs read on-chain 2026-12-04; derivation in docs/superpowers/specs/2026-12-04-deploy-trace-design.md.

    /// @dev lREACT sent with WingmanReactive's deployment. A react() that requests a callback costs about
    ///      (100,000 + 48,700) gas * 100 gwei = 0.0149 lREACT on Lasna, so this covers about 67 leader buys.
    uint256 internal constant REACTIVE_FUNDING = 1 ether;
    /// @dev ETH sent to WingmanExecutor after its deployment. A copy-buy callback costs about
    ///      (80,000 + 242,000) gas * 0.006 gwei * 1.1 = 0.0000021 ETH on Base Sepolia, so this covers about 47.
    uint256 internal constant EXECUTOR_FUNDING = 0.0001 ether;
}
