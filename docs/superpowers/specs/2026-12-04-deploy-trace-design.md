# 部署腳本和 trace：設計

日期：2026-12-04　狀態：已確認

## 目的
第一版的最後一項：把合約部署到 Base Sepolia 和 Lasna，在測試網跑通第一次「leader 的 Swap → Lasna 上的 Reactive 交易 →
Base Sepolia 的回調」，拿到評審要查的三個交易雜湊和延遲。評分的 Execution：鏈上查不到 Reactive 交易和它觸發的回調就不評。

## 目標
- 六支依序編號的 forge script，每一步都能單獨模擬、單獨重跑
- 06（leader 買進）廣播前先在 fork 上預演跟買，結果不是 Bought 就不廣播
- `script/trace.sh`：輸入來源交易，串出三跳並量延遲；`--recent N` 看最近 N 筆；`--status` 檢查會讓服務無聲停擺的狀態
- demo 金額等比例縮小，market 至少開得了 5 個池子
- 估算每次回調和每次 react() 的費用，數字附合約或文件依據；第一次試跑後用鏈上餘額變化核對

## 非目標
README（12/6 那一項）、合約原始碼驗證（sourcify）、重新部署的清理腳本、PairCreated 過濾、出場和止盈止損

## 反目標
- 腳本自動改寫 .env：廣播中途失敗會留下不存在的地址；重複的 key 時 forge 讀第一個、`source` 讀最後一個，兩邊會不一致
- 我執行任何 `--broadcast` 或需要私鑰的指令
- trace 需要有 API key 的 RPC，或官方 RPC 以外的服務

## 做法（已確認）
- **採用**：六支編號腳本，每支結束時印出要貼進 .env 的行；trace 以來源 txHash 為鍵，Lasna 那一跳從 CallbackRequest 找、
  回調那一跳從 CallbackHandled 找
- 不採用：一支跨兩條鏈的腳本（中途失敗時兩條鏈各部署一半）；改用沒有 200 塊上限的 RPC（別人用官方 RPC 重現會撞到上限）；
  系統合約的 `getCallbacks`（文件說能查回調送到哪，但目前對任何 Reactive 交易都回空陣列）

## 查證到的事實（2026-12-04，cast 查鏈上；文件見 dev.reactive.network 的 economy、rnk-rpc-methods）
- sepolia.base.org 的 eth_getLogs 一次最多 200 塊；Base Sepolia 0.2 秒一塊，200 塊約 40 秒；時間戳以秒計，同一秒有 5 塊
- Lasna RPC 的 eth_getLogs 一次最多 5 萬塊（10 萬會報錯）；Lasna 約 1.1 秒一塊；舊區塊已不提供（9,000,000 有、5,000,000 沒有），
  所以 `cast find-block` 在 Lasna 會失敗
- Lasna 上的 Reactive 交易：由 0x038E06667e42782E571EaB20432b9237F9bD6B82 送進系統合約，receipt 的 `rnkTxType` 是 `"r"`。
  系統合約在同一筆交易發出 `CallbackRequest(chainId, sender, recipient, version, configuration)`，三個 indexed 欄位是
  84532、WingmanReactive、executor；configuration 裡的 payload 含 `LeaderSwap.txHash`（來源交易）
- 回調交易：由 Reactive 的 operator（0xf9f61c1d…）送到 callback proxy；成功時 proxy 不發事件，
  executor 的 `CallbackHandled`（topic2 = 來源 txHash）是 Base Sepolia 這一跳唯一的記號
- 訂閱存在節點裡，鏈上讀不回來（文件：「Subscriptions live in the node, not in contract storage」）。
  Lasna RPC 的 `rnk_getFilters`（無參數）列出全部訂閱，每筆的 Configs 標明訂閱的 Reactive 合約和 `Active`；
  目前約 1 萬筆、4 MB。文件沒寫訂閱多久生效 → 部署 02 後實測
- Explorer：`https://sepolia.basescan.org/tx/<hash>`、`https://lasna.reactscan.net/tx/<hash>`（Reactscan 的 tx 頁實測可開）

## 腳本
每支先檢查 `block.chainid`，地址從 .env 讀（`vm.envAddress`），結束時印出要貼進 .env 的行。

| # | 檔案 | 帳號 | 鏈 | 做什麼 | 印出 |
|---|---|---|---|---|---|
| 01 | `01_DeployMarket.s.sol` | market | Base Sepolia | V2Factory、Launchpad、V2Router（WETH 用預部署的） | FACTORY、LAUNCHPAD、ROUTER |
| 02 | `02_DeployReactive.s.sol` | follower | Lasna | `WingmanReactive(84532, LEADER)`，部署時注資 `REACTIVE_FUNDING` | REACTIVE |
| 03 | `03_DeployExecutor.s.sol` | follower | Base Sepolia | 部署 executor（proxy、REACTIVE、WETH、FACTORY、LAUNCHPAD、`FEE_BPS`、demo 限額）；另送 `EXECUTOR_FUNDING` ETH 注資；包 `DAILY_CAP` 的 WETH 並授權給 executor | EXECUTOR |
| 04 | `04_SetExecutor.s.sol` | follower | Lasna | `setExecutor(EXECUTOR)` | — |
| 05 | `05_Launch.s.sol` | market | Base Sepolia | `launch{POOL_ETH}`，每次試跑發新幣 | TOKEN |
| 06 | `06_LeaderBuy.s.sol` | leader | Base Sepolia | 預演跟買，通過才買進（見下） | 下一步的 trace 指令 |

**06 的預演**（在 forge 模擬階段跑，所以就是 Base Sepolia 的 fork）：
1. 確認送出者是 .env 的 LEADER，不是就停
2. 廣播 `router.buy{LEADER_BUY}(TOKEN)`，記下它發出的事件
3. 停止廣播，從事件取出 leader 的 Swap，假扮 callback proxy 呼叫 `executor.onLeaderSwap(REACTIVE, swap)`，
   讀 `CallbackHandled` 的狀態；不是 Bought 就 revert 並印出狀態名稱，forge 因此不會廣播任何交易
4. 印出預演量到的回調 gas（鏈上冷 storage 的實際用量，用來核對費用估算）

不帶 `--broadcast` 跑 06 就是單純預演。預演只看得到 Base Sepolia 這一側；Lasna 那一側由 `trace.sh --status` 檢查。

**執行順序**：01 → 02 → 03 → 04 → 05 → `trace.sh --status` 全部正常 → 06 → `trace.sh <06 的交易雜湊>`。
每次廣播前，我先用 `--sender <地址>` 模擬那一步。

## Demo 數字（等比例 ×0.5）
比例不變，所以 maxDriftBps 的推算不變（跟買仍比 leader 貴約 449 bps）。

| 常數 | 舊 | 新 | 說明 |
|---|---|---|---|
| POOL_ETH | 0.002 | 0.001 | 等於 `Launchpad.MIN_ETH`，合約不用改 |
| LEADER_BUY | 0.00005 | 0.000025 | 池子的 2.5% |
| MAX_PER_TRADE | 0.00004 | 0.00002 | 池子的 2% |
| DAILY_CAP | 0.0004 | 0.0002 | 十筆 |
| MIN_LEADER_WETH | 0.00003 | 0.000015 | |
| MAX_DRIFT_BPS | 1000 | 1000 | 比例不變 |
| MAX_POSITIONS | 3 | 5 | 我的決定：5 次試跑都不必 setLimits（這一版倉位不會關閉） |
| REACTIVE_FUNDING（新） | | 1 lREACT | 見費用估算 |
| EXECUTOR_FUNDING（新） | | 0.0001 ETH | 見費用估算 |

預算（2026-12-04 領完水龍頭後：market 0.03、follower 0.0351 ETH + 2.01 lREACT、leader 0.01 ETH）：
- market：01 約 186 萬 gas，加 L1 資料費估 ≤ 0.00006 ETH；每個池子 0.001 + 約 106 萬 gas（≤ 0.00001 ETH）。
  0.03 ETH 約可開 29 個池子
- follower：Base Sepolia 用掉 0.0001 + 0.0002 + gas ≈ 0.00035 ETH；Lasna 用掉 1 + 部署和 setExecutor 的 gas
  ≈ 0.073 lREACT，剩約 0.94
- leader：每筆 0.000025 + 約 12 萬 gas

（gas 數字來自 `forge test --gas-report`：WingmanReactive 部署 608,684、executor 1,128,829、Launchpad 879,759、
V2Factory 664,823、V2Router 311,352、launch 約 1,061,647、buy 約 124,123、setExecutor 約 44,924。）

## 費用估算
兩邊用同一個公式（dev.reactive.network/economy：`fee = p_base ⋅ C ⋅ (g_used + K)`；
合約：`lib/system-smart-contracts/src/omni/CallbackProxy.sol` 的 `_callback`、`SystemContract.sol` 的 `trigger`）：

費用 = （回調或 react() 用掉的 gas + `_extraGas`）× max(tx.gasprice, basefee) × `_gasPriceCoeffPer1000` / 1000，失敗也照收

| | 每次回調（Base Sepolia） | 每次 react()（Lasna） |
|---|---|---|
| `_extraGas`（cast call） | 80,000（proxy 0x476F…） | 100,000（系統合約 0x8888…） |
| 係數（cast call） | 1100 | 1000 |
| 實際 gas price | 0.006 gwei：operator 最近 8 筆回調都是（basefee 0.005 + tip 0.001） | 100 gwei：最近 4 筆 Reactive 交易都是（= basefee） |
| 用掉的 gas | 跟買成交約 242,000（gas report 的 onLeaderSwap 最大值 238,970 + 冷呼叫約 2,600；預演會在 fork 上實測） | 請求回調約 48,700（gas report 的 react 最大值 46,136 + 冷呼叫） |
| 每次費用 | (80,000 + 242,000) × 0.006 gwei × 1.1 ≈ **0.0000021 ETH** | (100,000 + 48,700) × 100 gwei ≈ **0.0149 lREACT** |
| 注資夠幾次 | 0.0001 ETH ≈ **47 次跟買**；被擋下的回調只用 3～6 萬 gas，約 0.0000008 ETH | 1 lREACT ≈ **67 筆** leader 買單；形狀不符、沒請求回調的約 0.0128 lREACT |

- 先前設計文件寫的 0.019 lREACT 用的是 `cast gas-price` 的 112 gwei（一般交易含 tip）；Reactive 交易實際只付 basefee 100 gwei
- gas price 漲多少倍，費用就漲多少倍
- 核對：第一次試跑後，比較 WingmanReactive 在 Reactive 交易那一塊前後的 lREACT 餘額、executor 在回調那一塊前後的 ETH 餘額
  （兩者都是靠 `pay()` 把費用轉給系統合約／proxy，餘額變化就是實收費用），把實際數字補進這份文件

## trace.sh
bash + cast + jq；從 .env 讀 `BASE_SEPOLIA_RPC_URL`、`LASNA_RPC_URL`、`REACTIVE`、`EXECUTOR`。

- `trace.sh <來源 txHash>`
  1. 來源：Base Sepolia 的 receipt → 區塊、時間
  2. Reactive：在 Lasna 從最新區塊往回、每次 5 萬塊，找系統合約的 CallbackRequest（topics = 84532、REACTIVE、EXECUTOR），
     data 含來源 txHash 的那一筆；區塊時間早於來源交易就停
  3. 回調：在 Base Sepolia 從來源區塊往後、每次 200 塊，找 executor 的 CallbackHandled（topic2 = 來源 txHash），到最新區塊為止
  4. 還沒找到的跳，每幾秒再找一次，最多等 3 分鐘；最後仍缺，就印出哪幾跳有出現（含 Lasna 那一跳），再印 `--status` 的內容
- `trace.sh --recent N`：在 Lasna 往回找 WingmanReactive 最近 N 筆 CallbackRequest（最多往回約 50 萬塊），
  每筆照上面串出回調；最後印最小、中位數、最大延遲
- `trace.sh --status`：訂閱是否已登記且 Active（`rnk_getFilters`）、WingmanReactive 的 executor 有沒有設、lREACT 餘額和欠費、
  executor 的 ETH 餘額和欠費、follower 的 WETH 餘額和授權額度

輸出示意：
```
$ bash script/trace.sh 0xabc…
Leader buy   Base Sepolia  block 67290001  2026-12-04 12:00:01 UTC
             https://sepolia.basescan.org/tx/0xabc…
Reactive     Lasna         block 9931234   +4s
             https://lasna.reactscan.net/tx/0xdef…
Callback     Base Sepolia  block 67290061  +12s  Bought
             https://sepolia.basescan.org/tx/0x123…
```

## 實作順序（使用者定的：今晚先上鏈）
1. 六支腳本，加上「驗證」第 2 步的完整 fork 演練
2. `trace.sh --status`
3. `trace.sh <txHash>` 的基本三跳查詢
4. 第一次跑通之後再補：`--recent N` 和延遲的最小、中位數、最大

前三項完成就開始廣播。trace 的基本查詢寫得不順也不要卡住：三個交易雜湊先從 Basescan 和 Reactscan 手動找。

提醒：
- 跑通後立刻把三個交易雜湊和 explorer 連結記進這份文件：Lasna RPC 不提供太舊的區塊，不能只靠之後重查
- 每貼完一輪 .env 就跑一次 `--status`
- 止盈止損會訂閱 Sync，池子每筆交易都觸發一次 react()；12/6 重新部署前要多領 lREACT

## 驗證
1. `forge build`、`forge test` 全過：縮小後 test_demoNumbers 仍是 Bought、4 倍 leader 買單仍是 PriceDrift
2. 第一次廣播前，在 Base Sepolia fork 上一次跑完 01 → 03 → 05 → 06（REACTIVE 用假地址），06 的預演必須是 Bought；
   02 在 Lasna 模擬
3. 每次廣播前，我先模擬那一步
4. 02 廣播後，每幾秒查一次 `rnk_getFilters`，量出訂閱多久生效，記進這份文件
5. 06 之後 trace 三跳都在、狀態 Bought；核對費用估算
6. 勾掉 CLAUDE.md、commit（含 `broadcast/` 裡的部署紀錄）

## 我做的決定
- 縮小比例 ×0.5：池子剛好等於 `Launchpad.MIN_ETH`，合約不必改；水龍頭領完後 market 有 0.03 ETH，5 個池子綽綽有餘
  （原本提的 ×0.4 要把 MIN_ETH 降到 0.0005，只有在 market 只剩 0.005 時才需要）
- MAX_POSITIONS 改成 5
- 預演寫進 06 的模擬階段，不另開一支腳本：不會忘記跑，預演和真正買進看到的是同一個狀態
- 加 `--status`：等不到回調時印的就是這些，單獨拿出來也能在 06 前檢查 Lasna 那一側
- trace 用 jq 解析 JSON（Foundry 之外唯一的依賴）
- `.env.example` 加 FOLLOWER、LEADER、MARKET（公開地址）和部署出來的地址欄位
- `.claude/settings.json` 的 `python3 script/trace.py *` 改成 `bash script/trace.sh *`
- 廣播指令加 `--slow`：等上一筆上鏈才送下一筆，公開 RPC 比較不會出 nonce 錯誤

## 留給實作
- 腳本和 trace 的命名細節、輸出格式
- cast 1.10 的 `cast tx --json` 外面包了一層 `{schema_version, success, data}`，`cast receipt`、`cast logs` 沒包
  （兩條鏈都一樣）
- 官方 RPC 查到超過最新區塊的範圍會報錯，查詢範圍要夾在最新區塊以內
- 06 預演用的 eventId、txHash 可以是任意值（預演的狀態不會上鏈）

## 實測結果（2026-12-04 第一次上鏈）

**來源事件 → Reactive → 回調**（`bash script/trace.sh 0xcc56e890…` 的輸出）：

| 跳 | 鏈、區塊 | 時間 | 交易 |
|---|---|---|---|
| leader 買進 0.000025 ETH 的 WDEMO | Base Sepolia 67352114 | 13:51:31 UTC | [0xcc56e890cbc4aa64913a22f28761da23f288cc5c3edd74a82d3bd4ccdbfcad8e](https://sepolia.basescan.org/tx/0xcc56e890cbc4aa64913a22f28761da23f288cc5c3edd74a82d3bd4ccdbfcad8e) |
| WingmanReactive 的 react()，發出 CallbackRequest | Lasna 9937895 | +0 秒 | [0x8aba2de54a05f914b9db439368b99ededbb2bf1771aad5be8abffd0b96658617](https://lasna.reactscan.net/tx/0x8aba2de54a05f914b9db439368b99ededbb2bf1771aad5be8abffd0b96658617) |
| 回調：executor 跟買 0.00002 WETH，Bought | Base Sepolia 67352121 | +2 秒（7 塊） | [0x0936c196a1303c7047122d9f843af13be50cca0aec3f1d53beca5a21e979d409](https://sepolia.basescan.org/tx/0x0936c196a1303c7047122d9f843af13be50cca0aec3f1d53beca5a21e979d409) |

回調交易由 operator 0xf9f61c1d… 送到 callback proxy，裡面依序是 PositionOpened、WETH 從 follower 轉進池子、代幣轉進
executor、Sync、Swap、CallbackHandled。follower 的 WETH 從 0.0002 變 0.00018；executor 持有 18,618,372.4 顆 WDEMO，倉位數 1。

**合約**（之後重新部署時以新的為準）：

| 合約 | 鏈 | 地址 | 部署交易 |
|---|---|---|---|
| V2Factory | Base Sepolia | 0x9594e5562f49453a76977d9451E8D5948F467cC2 | 0x1a0e352b0512a7cfd45323feee543eb0863422853b9c6b92e5b5675fefb0eb8e |
| Launchpad | Base Sepolia | 0x4C72f1593C25aE412cE832B92F5D83d78DC71Bc7 | 0xe122c4ece37eb42ef58e753a1cfeeb1bbe090b028c2743b4dec581a655ced75d |
| V2Router | Base Sepolia | 0x2bF723735E65e899DD2e9E2A1F09F117F94E37fb | 0x356aab2b37bfe02aaeebbb2d7ed7cde79efd1019e061bb0da315182e2db7ecc3 |
| WingmanReactive | Lasna | 0x2c260CB28A9cc3769098c6219397305Fd798d730 | 0xe42bbde67e9768d8ed80f33a33a858bae94e52236b590df938d82f1806280df3 |
| WingmanExecutor | Base Sepolia | 0x636c4b0d5361AdCb259C1edA338fc32dDd685a7b | 0x26a2cc659ffd19f22c6d59fb9ade19c35417ae610900e38424124a0d645b5d72 |
| setExecutor | Lasna | — | 0xbda6d7e5272ed949fe1bc0db478cbefd6651ba4dc2fe1522487916f452a85e64 |
| WDEMO（05 發的幣）、池子 | Base Sepolia | 0x69320b6e35E38576303131cC266f0F9C6b3F481c、0xd2A7f5F972d3E70B3bBe67310C8E187b4Dd5Ae88 | 0x999f62e01949f68b3a948ce626a5ddbf792b8c00960e2a42aee20a08d3cdcf69 |

**訂閱生效**：WingmanReactive 部署在 Lasna 9937857（13:32:42 UTC）；13:32:54 第一次查 `rnk_getFilters` 已經是 Active，
所以最多 12 秒（監看程式每 5 秒查一次，實際可能更快）。

**實收費用**（合約在那一塊前後的餘額差）：

| | 實收 | 估算 | 換算 |
|---|---|---|---|
| 一次請求回調的 react() | 0.0128464 lREACT（100 gwei × 128,464 = 100,000 extraGas + 28,464） | 0.0149 | 1 lREACT ≈ 77 筆 leader 買單 |
| 一次跟買回調 | 0.000001973103 ETH（0.006 gwei × 1.1 × 298,955 = 80,000 extraGas + 218,955） | 0.0000021 | 0.0001 ETH ≈ 50 次跟買 |

兩個都比估算低：react() 實際只用了約 28,500 gas（估 48,700）；回調約 219,000（估 242,000）。
06 的預演在真實狀態上量到 242,452 gas，在全新 fork 上量到 192,424（冷、熱 storage 的差別）。

**上鏈時發現的問題**：trace 第一次找不到 Lasna 那一跳。Lasna RPC 這次回 `maxAllowedRange: 30000`（同一天稍早 50,000 塊可以查），
trace 又把查詢失敗當成「還沒找到」。已改成每段 10,000 塊，查詢失敗時印出 RPC 的錯誤。
