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
    /// @dev One position per trial run (each run launches a new token). A position closes when the leader exits or the
    ///      owner calls closePosition or withdrawPosition; one left open still counts, so raise this with setLimits if
    ///      runs pile up.
    uint256 internal constant MAX_POSITIONS = 5;
    /// @dev From test_demoNumbers_copyBuyIsBoughtWithRoomToSpare: the demo copy buy pays about 449 bps more per token
    ///      than the leader, and 1000 leaves 500+ bps for one more small trade landing first. A leader buy of 10% of
    ///      the pool (about 1200 bps) is refused as PriceDrift.
    uint256 internal constant MAX_DRIFT_BPS = 1000;
    /// @dev The floor of a leader exit or stop loss. The leader's own sale is already in a leader exit's benchmark
    ///      (test_demoNumbers_fourTimesDumpIsFollowedAgainstTheEstimate: even a four-times dump leaves no shortfall), so
    ///      all 20% is room for other traders in the seconds before the callback lands, on shallow testnet pools (as
    ///      MAX_DRIFT_BPS). Lower narrows what a sandwich can take, at the cost of more exits waiting for a retry;
    ///      10,000 always sells.
    uint256 internal constant EXIT_SLIPPAGE_BPS = 2000;
    /// @dev Take profit at +50% and stop loss at -30% of our average price.
    uint256 internal constant TAKE_PROFIT_BPS = 5000;
    uint256 internal constant STOP_LOSS_BPS = 3000;
    /// @dev The market's buy in step 08. From test_demoNumbers_pumpCrossesTheTakeProfit: after the demo copy it lifts
    ///      the price to about 1.68 times our average, past the +50% take profit.
    uint256 internal constant PUMP_ETH = 0.0003 ether;

    // Fees: (gas used + extraGas) * max(tx.gasprice, basefee) * coefficient / 1000, charged even on failure
    // (CallbackProxy._callback and SystemContract.trigger in system-smart-contracts; dev.reactive.network/economy).
    // Inputs read on-chain 2026-12-04; derivation in docs/superpowers/specs/2026-12-04-deploy-trace-design.md.

    /// @dev lREACT sent with WingmanReactive's deployment. Each react() costs about (100,000 + gas used) * 100 gwei on
    ///      Lasna, 0.0128 lREACT for the first run's copy buy. A whole round (leader buy, copy, leader sell, exit)
    ///      makes WingmanReactive react for the Swap, PositionOpened, the Syncs, the Transfer and PositionClosed:
    ///      0.066 lREACT measured on the 2026-12-04 checkpoint, so this covers about 15 rounds.
    uint256 internal constant REACTIVE_FUNDING = 1 ether;
    /// @dev ETH sent to WingmanExecutor after its deployment. A copy-buy callback costs about
    ///      (80,000 + 242,000) gas * 0.006 gwei * 1.1 = 0.0000021 ETH on Base Sepolia, so this covers about 47.
    uint256 internal constant EXECUTOR_FUNDING = 0.0001 ether;
}
