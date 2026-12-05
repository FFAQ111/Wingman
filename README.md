# Wingman

Copy-trade a "smart money" wallet's memecoin trades on-chain, without handing your private key to a bot.

When the wallet you follow (the **leader**) buys a token, Wingman buys it too. When the leader sells, or the price
reaches your take-profit or stop-loss line, Wingman sells the whole position. The watching and the deciding run on
[Reactive Network](https://reactive.network); the trades run in your own contract on Base.

- **Fully automatic:** copy buys, copy sells, take profit and stop loss. No off-chain bot, no server, no cron job.
- **No key handed over:** your WETH stays in your own wallet. An ERC-20 allowance caps what Wingman can spend, and
  sale proceeds are paid straight back to you.
- **Reactive does real work:** WingmanReactive filters the leader's trades, tracks positions, subscribes to a pool's
  price only while you hold it, and decides when to exit. Every callback is checked again on arrival.
- **Watch it work:** a read-only [monitor page](#watch-it-in-a-browser) shows every trade's three hops as they land,
  your position against its lines, and whether fees and limits still let the loop run.

Built for the Reactive Omni Buildathon, track 2 "Set It and Forget It". Live on Base Sepolia and Reactive Lasna
(testnets); see [Mainnet plan](#mainnet-plan).

**Demo video:** [youtu.be/DZpvPU9mvhc](https://youtu.be/DZpvPU9mvhc) (2:46, a live run on testnet)

**Live monitor:** [wingman-ffaq-111-s-projects.vercel.app](https://wingman-ffaq-111-s-projects.vercel.app) (read-only, reads both testnets from your browser)

## Contents

- [How it works](#how-it-works)
- [What the Reactive contract decides](#what-the-reactive-contract-decides)
- [Live on testnet](#live-on-testnet)
- [Run it yourself](#run-it-yourself)
- [Configuration](#configuration)
- [Owner controls](#owner-controls)
- [Security model](#security-model)
- [Known limitations](#known-limitations)
- [Mainnet plan](#mainnet-plan)
- [Tests](#tests)
- [Project layout](#project-layout)

## How it works

```mermaid
flowchart LR
  subgraph base1 ["Base Sepolia: events"]
    L["Leader wallet"]
    P["V2 pool"]
  end
  subgraph rn ["Reactive Lasna"]
    R["WingmanReactive<br/>subscribes and decides"]
  end
  subgraph base2 ["Base Sepolia: execution"]
    CP["Callback proxy"]
    X["WingmanExecutor<br/>re-checks, trades on the pool"]
    O["Your wallet<br/>WETH and allowance"]
  end
  L -- "Swap paid to the leader<br/>Transfer from the leader" --> R
  P -- "Sync, while we hold its token" --> R
  X -- "PositionOpened, PositionClosed" --> R
  R -- "requestCallback" --> CP
  CP -- "onLeaderSwap, onExit" --> X
  O -- "copy buy: WETH straight into the pool" --> P
  P -- "sale: WETH straight back to you" --> O
```

Two contracts:

- **WingmanReactive** ([src/WingmanReactive.sol](src/WingmanReactive.sol)) runs on Reactive Lasna. It subscribes to
  events on Base Sepolia, decides what they mean, and requests callbacks.
- **WingmanExecutor** ([src/WingmanExecutor.sol](src/WingmanExecutor.sol)) runs on Base Sepolia and belongs to you.
  It accepts callbacks only from the Reactive callback proxy, and only those requested by your WingmanReactive. It
  checks each request again against the chain as it is now, then trades directly on the pool (no router).

WingmanReactive subscribes to:

| Event | Filter | Why |
|---|---|---|
| Uniswap V2 `Swap`, from any pool | `to` (topic 2) = leader | the leader bought a token |
| ERC-20 `Transfer`, from any token | `from` (topic 1) = leader | the leader moved a token out |
| `PositionOpened`, `PositionClosed` | emitted by your executor | which positions we hold |
| Uniswap V2 `Sync` | the pool of a position we hold; added on open, removed on close | the pool's price |

Reactive only sees event logs: no transaction sender and no ETH value. A Swap whose recipient is the leader catches a
buy whichever router or wallet sent it, including buys with native ETH. Airdrops, address poisoning and plain
transfers make no Swap.

### Copy buy

1. The leader buys a token. The pool emits `Swap(to = leader)`.
2. WingmanReactive checks the shape of the swap (one token in, the other out) and requests `onLeaderSwap`.
3. On arrival the executor checks the pool, the token and the leader's trade (see the list below), then pulls WETH
   from your wallet straight into the pool. The tokens go to your executor, which emits `PositionOpened` with the
   position's take-profit and stop-loss prices.
4. WingmanReactive sees `PositionOpened`, starts tracking the position and subscribes to that pool's `Sync`.

The copy buy spends the same WETH as the leader, up to `maxPerTrade`. To make Wingman spend X, a faker has to spend
at least X for the leader first (but see [Known limitations](#known-limitations): much of it can come back).

### Take profit and stop loss

On every `Sync` of a held pool, WingmanReactive computes the price and compares it with the position's lines. At or
over the take-profit price, it requests a take profit; at or under the stop-loss price, a stop loss. The executor sells
only if the price is still over the line (take profit), or still under the line and not below a floor (stop loss).
The whole position is sold and the pool pays the WETH straight to you.

### Copy sell (leader exit)

When the leader moves out any amount of a token we hold, WingmanReactive requests an exit right away. Its floor comes
from E: the pool's reserves after the leader's tokens are sold into it, estimated from the last `Sync` seen. However
deep the leader's own sale goes, it is already in E, so it never blocks our exit; the floor only guards against other
traders moving the price in the seconds before the callback lands. If the exit is refused, WingmanReactive retries it
once the price is back at E or above (after a 20-second cooldown).

## What the Reactive contract decides

**WingmanReactive** (on Lasna, per event):

- **Does it look like a buy?** A Swap paying the leader must have well-formed data and take one token in and pay the
  other out; anything else is dropped before a callback is requested. Only the executor knows which side is WETH, so
  a sale by the leader passes here and is refused there (NotBuy).
- **Do we hold this token?** It tracks positions from `PositionOpened` and `PositionClosed`, so a leader Transfer of a
  token we do not hold, or one of zero value (used in address poisoning), costs no callback.
- **Dynamic subscriptions:** it subscribes to a pool's `Sync` when a position opens and unsubscribes when it closes,
  and keeps the latest reserves of each held pool.
- **Price checks:** the price is computed from the reserves as UQ112x112 (WETH per token unit times 2^112) with
  [src/libraries/PoolPrice.sol](src/libraries/PoolPrice.sol), the same library the executor uses, so both sides agree
  on whether a line was hit (equal counts as hit).
- **One exit request per Sync**, in order: take profit, then stop loss, then a pending leader-exit retry.
- **Cooldowns:** take profit, stop loss and leader-exit retries each wait 20 seconds (`COOLDOWN`, Lasna time) between
  requests. A leader Transfer is always requested at once.
- **Stop-loss benchmark:** when the price first falls through the line, the benchmark is the price just before the fall.
  While the price stays under the line, every 20 seconds the benchmark becomes the highest price seen in those 20
  seconds. To make us sell at a low price, that price has to stay under the line for 20 seconds.
- **Leader-exit benchmark E**, and its retry, as described above.

**WingmanExecutor** (on Base Sepolia, when the callback lands):

- Copy buy:
  1. The pool is a real pool: `factory.getPair(pool.token0(), pool.token1()) == pool`, checked before any transfer.
     `token0` and `token1` are read with a gas-capped static call, so a fake pool cannot burn the callback's gas.
  2. The token was launched by the whitelisted launchpad (no honeypots).
  3. The leader paid at least `minLeaderWeth`.
  4. Our average price is at most `maxDriftBps` above the leader's.
  5. The leader still holds the token.
  6. Per-trade cap, daily cap, open-position cap, your allowance and your WETH balance. A shortfall returns instead of
     reverting.
- Exits: take profit needs the price still at or over the line. Stop loss needs the price still at or under the line
  and the sale at least the benchmark's output times (1 - `exitSlippageBps`). A leader exit needs the sale at least
  E's output times (1 - `exitSlippageBps`). Otherwise the position stays and the callback reports why.
- Every callback emits `CallbackHandled(eventId, origin txHash, logIndex, status)`: Bought, Exited, or which check
  refused it. The origin transaction hash links the callback back to the trade that set it off.

## Live on testnet

Final deployment, 2026-12-05. Source code is not verified on the explorers yet.

| Contract | Chain | Address | Deploy transaction |
|---|---|---|---|
| WingmanReactive | Lasna | [0x90e3149934d36858fc3d186276c35bea0d24891e](https://lasna.reactscan.net/address/0x90e3149934d36858fc3d186276c35bea0d24891e) | [0x9cf4b1f4…](https://lasna.reactscan.net/tx/0x9cf4b1f4acc96160c7c66a989673c04fee1b15d9f65e89afd4fc6db282038291) |
| WingmanExecutor | Base Sepolia | [0xf093459EC4ebe17F301D44C184FC6687dfF9490A](https://sepolia.basescan.org/address/0xf093459EC4ebe17F301D44C184FC6687dfF9490A) | [0x00d2602a…](https://sepolia.basescan.org/tx/0x00d2602ab4ecbdd94b8fe54c77e2a14e71134d00775b8115bc5f2503453f64de) |
| `setExecutor` call | Lasna | | [0x1757b7b1…](https://lasna.reactscan.net/tx/0x1757b7b1853ba49de49b9a06a37036cbcd6a594a2793f29ba50b7a179c232f46) |
| V2Factory (demo) | Base Sepolia | [0x09d3791041D69C88Ad827A493181a1Dc90bc2954](https://sepolia.basescan.org/address/0x09d3791041D69C88Ad827A493181a1Dc90bc2954) | |
| Launchpad (demo) | Base Sepolia | [0x728deEddA83cb6929cdF96908e9cBc8DbdeF8740](https://sepolia.basescan.org/address/0x728deEddA83cb6929cdF96908e9cBc8DbdeF8740) | |
| V2Router (demo) | Base Sepolia | [0xA422bB945F19E74d0dAE964F415d587ccF2a256F](https://sepolia.basescan.org/address/0xA422bB945F19E74d0dAE964F415d587ccF2a256F) | |

Network contracts: the Reactive system contract `0x8888888888888888888888888888888888888888` on Lasna, the callback
proxy `0x476F44b11F5C942c58f4c8E3d0300E5710743585` on Base Sepolia, and WETH `0x4200000000000000000000000000000000000006`.

### Copy buy: leader buys, Reactive reacts, executor copies

Token WDEMO [0x063996cC…](https://sepolia.basescan.org/address/0x063996cC2718C1FDf3522856668621eC05a1075f), pool
[0x1e69657d…](https://sepolia.basescan.org/address/0x1e69657dA5C9B3D0670eB05a889D53df9f343351).

| Hop | Chain, block | Time | Transaction |
|---|---|---|---|
| The leader buys WDEMO for 0.000025 ETH | Base Sepolia 67649214 | 06:21:51 UTC | [0x8ac6d9a8b2f0baac74e4f31200509f85d15ecad2b49239880c3baa999ee872bc](https://sepolia.basescan.org/tx/0x8ac6d9a8b2f0baac74e4f31200509f85d15ecad2b49239880c3baa999ee872bc) |
| WingmanReactive's `react()` requests `onLeaderSwap` | Lasna 9992554 | same second | [0x8a2100e4ad2b760a697746f48a764b81ef91936903e4bb649c11879cca6eab16](https://lasna.reactscan.net/tx/0x8a2100e4ad2b760a697746f48a764b81ef91936903e4bb649c11879cca6eab16) |
| Callback: copy buy of 0.00002 WETH, **Bought** | Base Sepolia 67649220 | +1 s | [0x2068cfa4c24e543483a497479ea1ceb48fdb73cc69b5479898189236357517b5](https://sepolia.basescan.org/tx/0x2068cfa4c24e543483a497479ea1ceb48fdb73cc69b5479898189236357517b5) |

### Take profit: a market buy lifts the price, Reactive sees the Sync, executor sells

| Hop | Chain, block | Time | Transaction |
|---|---|---|---|
| Another account buys WDEMO for 0.0003 ETH (step 08) | Base Sepolia 67650329 | 06:25:34 UTC | [0x7cfb350a47baebd30db3f21edc5d06d9b4923f34fec73ad5a0cb9e5da9a91af9](https://sepolia.basescan.org/tx/0x7cfb350a47baebd30db3f21edc5d06d9b4923f34fec73ad5a0cb9e5da9a91af9) |
| `react()` on that buy's Sync requests `onExit`, kind TakeProfit | Lasna 9992761 | same second | [0xc5d87494e3dbbad56788698354ef267849f5649877fc7e1256976833e0d38b0a](https://lasna.reactscan.net/tx/0xc5d87494e3dbbad56788698354ef267849f5649877fc7e1256976833e0d38b0a) |
| Callback: the whole position sold, **Exited** | Base Sepolia 67650334 | +1 s | [0x1b08b916f1c13dc580a0fb92e33293a09a10748afb961fc2627781b97aaa030c](https://sepolia.basescan.org/tx/0x1b08b916f1c13dc580a0fb92e33293a09a10748afb961fc2627781b97aaa030c) |

The position (18,618,372.42 WDEMO, bought for 0.00002 WETH) sold for 0.000032736539829326 WETH: **+63.7%**, paid
straight to the follower's wallet. This matches `test_demoNumbers_pumpCrossesTheTakeProfit`.

### Copy sell: leader sells, Reactive reacts, executor follows

A second round on a new token, WDEMO
[0x49b381C6…](https://sepolia.basescan.org/address/0x49b381C691051DF7Ef7EFeB55133C84d08e3F4D9), pool
[0xdb7978e7…](https://sepolia.basescan.org/address/0xdb7978e7C108A794c78755eDe65119e68F79a575). Its copy buy:
[0x683c4fae…](https://sepolia.basescan.org/tx/0x683c4faeb6837dabc302887d22c463964e04c7518fb003f449be8bfa5713dcb8)
→ [0x3d461f87…](https://lasna.reactscan.net/tx/0x3d461f870b6b66f1cccfa360050b54fcd5f24205d7df8a28bbb937a033037e16)
→ [0xf053ce84…](https://sepolia.basescan.org/tx/0xf053ce84b190f66bdae9d4d42d610e094b66ef509b8a696ed6e5a09b5ba2786c) (Bought, +1 s).

| Hop | Chain, block | Time | Transaction |
|---|---|---|---|
| The leader sells all its WDEMO (step 07) | Base Sepolia 67658957 | 06:54:20 UTC | [0x7c83982f08c5900227c2cbae5b24635ce6cacad3b696feac6748679c4439ec48](https://sepolia.basescan.org/tx/0x7c83982f08c5900227c2cbae5b24635ce6cacad3b696feac6748679c4439ec48) |
| `react()` on the leader's Transfer requests `onExit`, kind LeaderExit | Lasna 9994362 | same second | [0x92990fa23d21738eb5c934a1e794e94a990991e68355d5ea258befab597652c0](https://lasna.reactscan.net/tx/0x92990fa23d21738eb5c934a1e794e94a990991e68355d5ea258befab597652c0) |
| Callback: the whole position sold, **Exited** | Base Sepolia 67658963 | +1 s | [0x4430521478a161f9d79d4c92bc1cb840d12dc4e86dfa130fee7d8552f7fb892d](https://sepolia.basescan.org/tx/0x4430521478a161f9d79d4c92bc1cb840d12dc4e86dfa130fee7d8552f7fb892d) |

The position sold for 0.000018919611250232 WETH after a 0.00002 WETH copy buy: **-5.4%** for the round trip. That is
the swap fees and price impact of a 0.001 ETH testnet pool, paid twice (buy and sell).

### Fees actually paid

| | Paid |
|---|---|
| Copy-buy callbacks (executor, blocks 67649220 and 67653516) | 0.0000023272788 and 0.0000020827224 ETH |
| Take-profit callback (executor, block 67650334) | 0.000001226703368093 ETH |
| Leader-exit callback (executor, block 67658963) | 0.0000012456048 ETH |
| WingmanReactive: the subscriptions from `setExecutor` and every `react()` of both rounds | 0.1477728 lREACT (1 → 0.8522272) |

Callback gas measured by the scripts' rehearsals on real chain state: copy buy 296,127 and 259,073, take profit 128,901,
leader exit 131,787.

### Check it yourself

`script/trace.sh` follows a trade on Base Sepolia to its Reactive transaction and its callback, and times each hop:

```
$ bash script/trace.sh 0x7cfb350a47baebd30db3f21edc5d06d9b4923f34fec73ad5a0cb9e5da9a91af9
Trade        Base Sepolia  block 67650329   2026-12-05 06:25:34 UTC
             https://sepolia.basescan.org/tx/0x7cfb350a47baebd30db3f21edc5d06d9b4923f34fec73ad5a0cb9e5da9a91af9
Reactive     Lasna         block 9992761    +0s
             https://lasna.reactscan.net/tx/0xc5d87494e3dbbad56788698354ef267849f5649877fc7e1256976833e0d38b0a
Callback     Base Sepolia  block 67650334   +1s  Exited
             https://sepolia.basescan.org/tx/0x1b08b916f1c13dc580a0fb92e33293a09a10748afb961fc2627781b97aaa030c
```

It links the hops through the origin transaction hash, which WingmanReactive puts in the callback payload and the
executor indexes in `CallbackHandled`. The two chains' block timestamps are whole seconds from different clocks, so
the Reactive hop can show as `+-1s`. Other modes: `bash script/trace.sh --recent 10` and `bash script/trace.sh --status` (below).

### Watch it in a browser

[web/index.html](web/index.html) is a read-only monitor. The page reads both chains' public RPCs itself (and Blockscout
for the executor's older events): no wallet, no server, no API key. Each row is one event Wingman reacted to, shown as
its three hops with links. Below them: the open position against its take-profit and stop-loss lines, and what keeps
the loop running (fees on both chains, how many copy buys the limits still allow, subscriptions). It refreshes every
2 seconds.

```
python3 -m http.server 8000 -d web    # then open http://localhost:8000
```

It is also hosted at https://wingman-ffaq-111-s-projects.vercel.app. `?reactive=0x...&executor=0x...` points it at your own deployment.

![The monitor page, reading the 12/5 run](docs/monitor.png)

## Run it yourself

### Requirements

- [Foundry](https://getfoundry.sh) (`forge`, `cast`), `jq` and `bash`.
- Three Foundry keystore accounts: `follower` (you), `leader` (the wallet to follow) and `market` (launches the demo
  token and moves its price). Create each with `cast wallet import <name> --interactive`. Private keys stay in the
  keystore; nothing here reads them.

```
git clone --recurse-submodules https://github.com/FFAQ111/Reactive.git
cd Reactive
forge build
cp .env.example .env    # then fill in FOLLOWER, LEADER and MARKET (public addresses)
```

`.env` holds the RPC URLs and the deployed addresses. Each script prints the `KEY=0x...` lines to put there: replace
the value on the existing line rather than adding a second one. `.env` must not hold private keys, and if your RPC URL
contains an API key, do not commit it.

### Test funds

- **Base Sepolia ETH:** see the faucets listed at https://docs.base.org/base-chain/tools/network-faucets. The Coinbase
  CDP faucet gives 0.0001 ETH per claim, at most 0.1 ETH in any 24 hours.
- **lREACT** (Reactive Lasna gas): call `request(address)` on the Reactive faucet contract on Base Sepolia,
  `0x2afaFD298b23b62760711756088F75B7409f5967`, with ETH attached. 1 ETH gives 100 lREACT on Lasna, to the address in
  the argument. Do not send more than 5 ETH in one transaction: the excess is lost. Source:
  https://dev.reactive.network/reactive-mainnet ("Get Testnet REACT"). For example, 2 lREACT for the follower:

  ```
  cast send 0x2afaFD298b23b62760711756088F75B7409f5967 "request(address)" <follower address> --value 0.02ether --rpc-url base_sepolia --account follower
  ```

- About enough for the demo: follower 0.035 ETH and 2 lREACT, market 0.03 ETH, leader 0.01 ETH.

### Steps

Every command has the form
`forge script script/0N_<Name>.s.sol --rpc-url <base_sepolia|lasna> --account <account> --broadcast`
(`base_sepolia` and `lasna` are the RPC aliases in `foundry.toml`). Leave out `--account ... --broadcast` and add
`--sender <address>` to simulate a step first.

| Step | Account | Chain | What it does | Put in `.env` |
|---|---|---|---|---|
| `01_DeployMarket` | market | base_sepolia | Deploys the demo market: factory, launchpad, router | `FACTORY`, `LAUNCHPAD`, `ROUTER` |
| `02_DeployReactive` | follower | lasna | Deploys WingmanReactive for `LEADER`, funded with 1 lREACT; subscribes to the leader's swaps and transfers | `REACTIVE` |
| `03_DeployExecutor` | follower | base_sepolia | Deploys your WingmanExecutor, funds it with 0.0001 ETH for callback fees, wraps 0.0002 ETH into WETH and approves the executor for it | `EXECUTOR` |
| `04_SetExecutor` | follower | lasna | Points WingmanReactive at the executor and subscribes to its position events (once only) | |
| `05_Launch` | market | base_sepolia | Launches a new demo token with a 0.001 ETH pool | `TOKEN` |
| `06_LeaderBuy` | leader | base_sepolia | The leader buys `TOKEN`; Wingman copies it | |
| `07_LeaderSell` | leader | base_sepolia | The leader sells all its `TOKEN`; Wingman exits | |
| `08_MarketPump` | market | base_sepolia | The market buys 0.0003 ETH of `TOKEN`, past the take-profit line; Wingman takes the profit | |

For example:

```
forge script script/06_LeaderBuy.s.sol --rpc-url base_sepolia --account leader --broadcast
bash script/trace.sh <the buy's transaction hash>
```

**Rehearsal before broadcast.** Steps 06, 07 and 08 rehearse the callback on a fork before forge sends anything: the
executor receives the copy buy or exit the way the callback proxy would deliver it, and the script reverts, so nothing
is sent, unless the verdict is the expected one (Bought, or Exited). The rehearsal sees only Base Sepolia; check the
Lasna side with `trace.sh --status`.

**Checks between steps:**

- After 04, and after every change to `.env`: `bash script/trace.sh --status` shows the four subscriptions, the
  wiring between the two contracts, both fee balances, and your WETH and allowance.
- After 06: `bash script/trace.sh <hash>` shows the copy buy's callback. Before 07 or 08, `--status` must show
  WingmanReactive tracking `TOKEN`'s position with its Sync subscription active (a sell or pump before that is not
  followed). It also shows how far the price is from the take-profit and stop-loss lines.
- After 07 or 08: `bash script/trace.sh <hash>` shows the exit's callback.

**Every new round needs a new token** (step 05): the executor skips a token it already holds. A position closes when
the leader exits, at take profit or stop loss, or by `closePosition` or `withdrawPosition`; an open one counts toward
`maxPositions` (raise it with `setLimits` if rounds pile up).

## Configuration

The executor's `Limits` (set in the constructor and by `setLimits`). Demo values are in
[script/DemoConfig.sol](script/DemoConfig.sol), with the reasoning for each, and
`test/WingmanExecutor.t.sol` checks that they work together.

| Field | Meaning | Demo value |
|---|---|---|
| `maxPerTrade` | WETH per copy buy: the smaller of the leader's WETH and this | 0.00002 WETH (2% of the pool) |
| `dailyCap` | WETH per UTC day | 0.0002 WETH (ten copy buys) |
| `minLeaderWeth` | leader buys below this are ignored | 0.000015 WETH |
| `maxDriftBps` | our average price may be at most this much above the leader's | 1000 (10%) |
| `maxPositions` | open positions at most | 5 |
| `exitSlippageBps` | floor of a leader exit or stop loss, below its benchmark; 10,000 always sells | 2000 (20%) |
| `takeProfitBps` | take-profit price, above the position's average price | 5000 (+50%) |
| `stopLossBps` | stop-loss price, below the position's average price | 3000 (-30%) |

- **`exitSlippageBps` defaults to 20% to suit shallow testnet pools**, like `maxDriftBps`. The leader's own sale is
  already in the benchmark E, so all of it is room for other traders in the seconds before the callback lands. A lower
  value narrows what a sandwich can take, at the cost of more exits waiting for a retry. It is your choice: 100%
  (10,000) always sells.
- A position's take-profit and stop-loss prices are fixed when it opens.
- Cooldown between exit requests of one kind: 20 seconds (`WingmanReactive.COOLDOWN`).
- Pool fee: 30 bps (`FEE_BPS`, as Uniswap V2), set in the executor's constructor. It must not be below the pool's real
  fee, or every copy buy fails the pool's K check.
- Demo amounts are tiny to fit faucet limits: each pool starts with 0.001 ETH, the leader buys 0.000025 ETH, and the
  copy buy is 0.00002 WETH. WingmanReactive starts with 1 lREACT (about 15 rounds) and the executor with 0.0001 ETH
  (about 47 copy-buy callbacks).

## Owner controls

Your executor (Base Sepolia, owner = the follower account):

```
# Sell a whole position now, for at least <minWethOut> wei of WETH (the way out when an automatic exit was refused)
cast send <EXECUTOR> "closePosition(address,uint256)" <token> <minWethOut> --rpc-url base_sepolia --account follower
# Send a position's tokens to you unsold (when its pool cannot pay)
cast send <EXECUTOR> "withdrawPosition(address)" <token> --rpc-url base_sepolia --account follower
# Change the limits: (maxPerTrade, dailyCap, minLeaderWeth, maxDriftBps, maxPositions, exitSlippageBps, takeProfitBps, stopLossBps)
cast send <EXECUTOR> "setLimits((uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256))" "(<maxPerTrade>,<dailyCap>,<minLeaderWeth>,<maxDriftBps>,<maxPositions>,<exitSlippageBps>,<takeProfitBps>,<stopLossBps>)" --rpc-url base_sepolia --account follower
# Take back leftover fee ETH
cast send <EXECUTOR> "withdrawEth(uint256)" <wei> --rpc-url base_sepolia --account follower
# Pay off a fee debt to the callback proxy (anyone can call it once the executor holds enough ETH)
cast send <EXECUTOR> "coverDebt()" --rpc-url base_sepolia --account follower
# Raise, lower or revoke what Wingman may spend (0 stops all copy buys)
cast send 0x4200000000000000000000000000000000000006 "approve(address,uint256)" <EXECUTOR> <wei> --rpc-url base_sepolia --account follower
```

Your WingmanReactive (Lasna, owner = the follower account):

```
# Stop copying buys; open positions still exit as usual
cast send <REACTIVE> "stopFollowing()" --rpc-url lasna --account follower
# Copy buys again, with the same subscription
cast send <REACTIVE> "resumeFollowing()" --rpc-url lasna --account follower
# Forget a position whose PositionClosed was missed (close the position yourself if it is still open)
cast send <REACTIVE> "untrack(address)" <token> --rpc-url lasna --account follower
# Take back lREACT
cast send <REACTIVE> "withdraw(uint256)" <wei> --rpc-url lasna --account follower
# Pay off a fee debt to the system contract
cast send <REACTIVE> "coverDebt()" --rpc-url lasna --account follower
```

Both contracts pay their own fees: WingmanReactive in lREACT on Lasna, the executor in ETH on Base Sepolia. Top them up
with a plain transfer. **A contract that runs out stalls silently**, so check `bash script/trace.sh --status`.

When redeploying: first revoke the old executor's WETH allowance (the old WingmanReactive keeps calling it back while
it has lREACT), then take back the old executor's ETH with `withdrawEth` and all of the old WingmanReactive's lREACT
with `withdraw`.

## Security model

- **No key handed over.** You sign only the setup: deploy, fund, approve. After that every trade is a Reactive
  callback into your own executor.
- **Your WETH stays in your wallet.** A copy buy moves WETH from your wallet straight into the pool with
  `transferFrom`; the allowance caps the total. WETH never sits in the executor.
- **Money only goes to you.** The pool pays sale proceeds straight to the owner. `withdrawEth`, `withdraw`,
  `closePosition` and `withdrawPosition` pay only the owner. The one other payee is the Reactive network itself:
  fees paid to the callback proxy or the system contract.
- **Two locks on every callback.** `onlyServiceProvider` (only the callback proxy may call) and
  `onlyCallbackSender` (only callbacks requested by your WingmanReactive). Its address is fixed at deployment.
- **Refusals return, they do not revert.** A reverted callback is charged the same, so a failed check returns and
  reports its reason in `CallbackHandled`.
- **Each event once.** The event id is the hash of the whole log record. The executor marks it before any external
  call, so a replayed event is refused as Duplicate.
- **Fake pools are refused first.** Any contract can emit a Swap that names the leader. The executor checks the pool
  against the factory before any transfer, and reads the fake pool with a gas cap.

## Known limitations

### Fake trades and spam

- **A determined faker can get most of the money back.** Anyone willing to spend more than `minLeaderWeth` buying for
  the leader can fake a trade: pump the pool, buy for the leader at the pumped price (so `maxDriftBps` passes), wait
  for our copy buy, then dump. Most of what they spent comes back, plus a share of our copy buy. It pays once a copy
  buy is more than about 0.5% of the pool's WETH before the pump (they need several times the pool's depth, held until
  the callback lands); the demo's copy buy is 2% of its pool. The executor cannot see the price before the pump, a cap
  proportional to reserves does not help (the pump grows the reserves), and the Sync subscription starts only after
  the position opens. Loss is capped at `maxPerTrade` per position and `dailyCap` per day.
- **Fake Swaps cost callback fees.** Any contract can emit a Swap paying the leader. The executor refuses it and caps
  the gas spent reading the fake pool, but each fake event still costs one callback fee; enough of them can drain the
  prepaid fees and stall the service.
- **Anyone can launch on the whitelisted launchpad.** Someone can launch a token, buy a little of it for the leader
  (just over `minLeaderWeth`), get it copied and fill the position slots; later real copy buys are refused as
  MaxPositions.
- **A leader sale that receives WETH directly** passes WingmanReactive's shape filter and is refused only at the
  executor (NotBuy), one extra callback fee each time. Filtering by the factory's `PairCreated` would fix this (see
  [Mainnet plan](#mainnet-plan)).

### What gets followed

- Buys through a router that receives the tokens first and then forwards them are not detected.
- Multi-hop routes are not followed.
- Any leader transfer out of a held token, however small, exits the whole position: if the leader sells part, we sell
  everything.

### Exits and sandwiches

- **Exits can be sandwiched within the slippage.** The Transfer or Sync that triggers an exit is public, and the
  callback takes seconds. Someone can dump first (within the allowed range), let us sell, then buy back. Each exit can
  lose up to about `exitSlippageBps` (demo: 20%) this way; the leader's own sale is already in E and does not use this
  room. Base having no public mempool does not help: the attacker watches events already on chain.
- **A leader exit can use a low benchmark.** If the leader's transfer is not a sale into our pool (a move to another
  wallet, or a sale elsewhere), E is too low and the floor looser, at worst like 100%. It never blocks the exit.
- **A refused leader exit waits.** It is retried after the cooldown, on a Sync whose price is back at E or above. If
  the price never comes back, the stop loss, the take profit or a manual close has to do it.
- **Stop loss can sell as low as about the stop price times (1 - `exitSlippageBps`)** (demo: 80% of the stop price):
  an attacker first holds the price just above the line, so WingmanReactive records it, then dumps through the line in
  one trade. To make us sell lower, the price has to stay under the line for a full 20 seconds, during which anyone can
  buy it cheap.
- **Stop loss cannot keep up with a very fast fall.** If one trade falls further than the floor, the first stop loss is
  refused; the next trade at least 20 seconds later can sell, and if nobody trades, nothing sells (most often a rug
  pull near zero). In a crash falling more than the floor (demo 20%) every 20 seconds, the benchmark is always the
  previous window's highest price, so it sells only once the fall slows.
- **The stop loss can be held off,** at a cost to the attacker: every 20 seconds, buy the price up (still under the line)
  and sell it back in one transaction, so each window's highest price stays high and each stop loss is refused
  (ExitSlippage, one extra callback fee each time). The attacker pays the round-trip fees for no profit, and the owner
  can close by hand. This is the price of using each window's highest price.
- **A missed trigger waits for the next trade.** Triggers are checked only on a new Sync, so one missed during a
  cooldown waits for the pool's next trade. Someone can pump and dump (or dump and buy back) in one transaction to set
  off a take profit or stop loss that the executor then refuses, starting that kind's 20-second cooldown.
- **Timing is Lasna time.** Cooldowns and the stop-loss window use `block.timestamp` on Lasna when `react()` runs, not
  the time of the trade on Base. With uneven Reactive latency a window can be longer or shorter than real time: two
  Syncs 0.2 seconds apart on Base, with Lasna pausing 20 seconds between them, make a dip that lasted 0.2 seconds the
  benchmark. An attacker cannot control Lasna's latency; they can only hope for it.
- **A leader dump that also crosses the stop loss** requests two exits; the second returns NoPosition, one extra
  callback fee.

### Reactive: order, missed events and fees

- **WingmanReactive learns of a position only from `PositionOpened`.** If it is out of lREACT at that moment, the
  position never exits on its own; close it by hand.
- **Order of events.** If Reactive handles a leader transfer before our `PositionOpened`, the transfer is ignored ("no
  position") and the position stays open: for example, the leader sells part in the same block before our copy buy
  (with enough left that the copy still goes through), or the network handles events out of block order (we found no
  ordering guarantee in the docs). If a Sync in the same transaction is handled before the leader's Transfer, E counts
  the leader's sale twice: E is too low and the floor looser, leaving more room for a sandwich, but the exit is not
  blocked.
- **Benchmarks can be stale.** Syncs between the copy buy and the Sync subscription going live, or while
  WingmanReactive is paused for unpaid fees, are not seen, so E and the stop-loss benchmark come from older reserves.
  Steps 07 and 08 rehearse with the reserves now, and `trace.sh --status` compares the two.
- **A missed `PositionClosed`** (for example while out of lREACT) leaves the position tracked: every later leader
  transfer of that token costs a callback (NoPosition), Syncs keep costing lREACT, and while the price is over E a
  leader-exit retry goes out every 20 seconds. Clear it with `untrack(token)`.
- **`react()` costs lREACT on every event.** While a position is open, every trade in its pool (Sync) and every leader
  transfer of any token runs `react()`; anyone can call `sync()` on a tracked pool to make WingmanReactive pay again.
  After `stopFollowing()` the leader-Transfer subscription stays, so with no position open each leader transfer still
  costs one `react()`.

## Mainnet plan

The contracts take every address as a constructor argument, so moving to mainnet is configuration plus one design
change:

- **Constants** ([script/Config.sol](script/Config.sol)): Base mainnet (chain ID 8453), its Reactive callback proxy
  (`0xCc780DdE33f56f55dE778D42c930959374a4a068` per https://dev.reactive.network/origins-and-destinations), WETH
  (the same OP Stack predeploy, `0x4200000000000000000000000000000000000006`), the DEX's V2 factory and its fee
  (Uniswap V2 30 bps, PancakeSwap V2 25 bps), and Reactive Mainnet for WingmanReactive. Re-check every address at
  https://dev.reactive.network before deploying.
- **Honeypot defense.** The whitelisted launchpad answers `isLaunched(token)`, an interface of our own
  ([src/interfaces/ILaunchpad.sol](src/interfaces/ILaunchpad.sol)). Real launchpads do not have it, and many tokens are
  deployed directly, so on mainnet this check would refuse every copy buy. It needs a replacement that still keeps
  unsellable tokens out, such as an owner-kept list of tokens or token code hashes, or a test sale before buying.
- **Why the rest carries over:** [test/UniswapV2Layout.t.sol](test/UniswapV2Layout.t.sol) pins the `Swap` and `Sync`
  topic0 and the Swap recipient's position (topic 2) to Uniswap V2's mainnet values, and ERC-20 `Transfer` is
  standard, so the same subscriptions match real pools.
- **Next:** subscribe to the factory's `PairCreated` and accept only registered pools in WingmanReactive, so fake Swaps
  stop costing callback fees (the demo V2Factory does not emit `PairCreated` yet).

## Tests

```
forge test -vv
```

165 tests pass and 2 are skipped: the two fork tests, which run only against a live chain:

```
forge test --fork-url base_sepolia --match-test test_baseSepoliaSteps -vv   # 01 -> 03 -> 05 -> 06 -> 07, then 05 -> 06 -> 08
forge test --fork-url lasna --match-test test_lasnaSteps -vv                # 02 -> 04
```

| File | Tests |
|---|---|
| [test/EndToEnd.t.sol](test/EndToEnd.t.sol) | the whole loop with reactive-test-lib, including the two event-id tests: two different leader buys in one block get different ids; the same log record delivered twice gets the same id and is handled once |
| [test/WingmanExecutor.t.sol](test/WingmanExecutor.t.sol) | the executor's checks and trades, called as the callback proxy; the demo numbers |
| [test/WingmanReactive.t.sol](test/WingmanReactive.t.sol) | WingmanReactive's filters, tracking, triggers, cooldowns and owner functions, with fake pools, tokens and executor |
| [test/PoolPrice.t.sol](test/PoolPrice.t.sol) | price math, including a fuzz test that E is never more optimistic than really selling |
| [test/DemoMarket.t.sol](test/DemoMarket.t.sol) | the demo token, launchpad, factory, pool and router |
| [test/UniswapV2Layout.t.sol](test/UniswapV2Layout.t.sol) | Swap and Sync topics pinned to Uniswap V2 mainnet; ERC-20 Transfer |
| [test/DeployScripts.t.sol](test/DeployScripts.t.sol) | every script refuses the wrong chain; the fork runs above |

## Project layout

```
src/
  WingmanReactive.sol      Lasna: subscribes, decides, requests callbacks
  WingmanExecutor.sol      Base Sepolia: the callback contract; checks again on arrival, trades directly on the pool
  libraries/PoolPrice.sol  price math shared by both: price now, line checks, the leader-exit estimate E
  interfaces/
    IWingmanExecutor.sol   the cross-chain interface: callback functions and events, defined only here
    IUniswapV2.sol         V2 Swap and Sync events, pool and factory functions
    IWETH.sol              WETH9 deposit and withdraw (demo)
    ILaunchpad.sol         the whitelisted launchpad's isLaunched (honeypot defense)
  demo/                    the test market: MemeToken, Launchpad, V2Factory, V2Pair, and a minimal V2Router
                           for buying and selling with native ETH
script/
  Config.sol               network constants, each with its official source
  DemoConfig.sol           demo amounts and limits, shared by tests and scripts
  Rehearsal.sol            shared by 06, 07, 08: reads the verdict of a rehearsed callback
  01_*.s.sol ... 08_*.s.sol  deployment and demo steps, in order
  trace.sh                 follows a trade to its callback; --status, --recent
test/                      see Tests; mocks/ holds the test doubles
web/index.html             the read-only monitor page: one file, reads both chains from the browser
```

## License

MIT, see [LICENSE](LICENSE).
