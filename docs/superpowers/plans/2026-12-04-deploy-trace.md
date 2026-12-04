# 部署腳本和 trace Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 六支部署腳本（06 廣播前在 fork 上預演跟買）和 `script/trace.sh`，今晚在測試網跑通第一次「leader 的 Swap → Lasna 的 Reactive 交易 → Base Sepolia 的回調」，把三個交易雜湊記下來。

**Architecture:** 每支 `script/NN_*.s.sol` 是一個 forge-std `Script`，`run()` 先檢查鏈、從 .env 讀地址、`vm.startBroadcast()`（送出者由 `--account` 決定）、結束時印出要貼進 .env 的 `KEY=0x…`。06 在廣播 leader 買進之後、同一次模擬裡假扮 callback proxy 呼叫 `onLeaderSwap`，狀態不是 Bought 就 revert，forge 因此不廣播。`test/DeployScripts.t.sol` 在 Base Sepolia、Lasna 的 fork 上依序呼叫各腳本的 `run()`（測試裡所有角色都是 forge 預設送出者 `DEFAULT_SENDER`），不加 `--fork-url` 時自動 skip。`script/trace.sh`（bash + cast + jq）以來源 txHash 為鍵：Lasna 那一跳從系統合約的 CallbackRequest 找，回調那一跳從 executor 的 CallbackHandled 找。

**Tech Stack:** Solidity 0.8.29、Foundry（forge 1.10.1、forge-std v1.15.0）、bash、cast、jq

**Spec:** `docs/superpowers/specs/2026-12-04-deploy-trace-design.md`

## Global Constraints

- `pragma solidity 0.8.29;`；import 寫成 `import { X } from "...";`；commit 前跑 `forge fmt`、`forge lint`（維持沒有輸出）
- 程式碼、註解、commit 訊息用英文；commit 訊息最後一行 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`
- 我不跑 `--broadcast`、`--account`、`cast send`；只跑 build、test、不廣播的 `forge script`（`--sender <地址>`）、唯讀的 cast
- 固定常數只從 `Config`、`DemoConfig` 來；部署出來的地址只從 .env 讀（`vm.envAddress`）；腳本不寫任何檔案
- 腳本先檢查 `block.chainid`，訊息固定為 `"run with --rpc-url base_sepolia"` 或 `"run with --rpc-url lasna"`
- trace.sh 只用 bash、cast、jq；eth_getLogs 視窗 Base Sepolia 200 塊、Lasna 50,000 塊；狀態名稱照 `IWingmanExecutor.Status` 的順序
- 帳號地址：follower `0xc81F123eE42587FB5dCD00b6Fef3b8cC8303cdD8`、leader `0xEae4f66d262AC54eC39B7b406eed4Be7A264ECDe`、
  market `0x0FE907F319501Bb11c91A1711f6066b9c0Aea7bE`

## Review Focus

1. .env 貼錯（FACTORY、LAUNCHPAD 對調、REACTIVE 不是 executor 認的那個、沿用上一輪的 TOKEN）：06 的預演要擋下並說出狀態，`--status` 要指出哪一項不對 → Task 2 `test_baseSepoliaSteps_rehearseTheCopyBuy` 核對 executor 的每個建構子參數和第二段的重複買單、Task 3 的「Executor accepts REACTIVE」檢查
2. 在錯的鏈上跑腳本（例如 03 用了 `--rpc-url lasna`）：要在廣播前停下 → Task 2 `test_scripts_refuseTheWrongChain`
3. 06 用 leader 以外的帳號跑：那筆 Swap 不付給 LEADER，Reactive 不會跟，06 要拒絕 → Task 2 `test_baseSepoliaSteps_rehearseTheCopyBuy` 第三段
4. 預演不是 Bought（同一個幣第二次買是 Holding）：06 要 revert 並帶出狀態名稱 → Task 2 `test_baseSepoliaSteps_rehearseTheCopyBuy` 第二段
5. 回調晚到或沒到、官方 RPC 的 200 塊上限、查詢範圍超過最新區塊：trace 要分段查、範圍夾在最新區塊以內，最後說出哪一跳沒出現而不是當掉 → Task 4 Step 2

---

### Task 1: DemoConfig 縮小一半、加注資常數

**Files:**
- Modify: `script/DemoConfig.sol`

**Interfaces:**
- Produces: `DemoConfig.POOL_ETH = 0.001 ether`、`LEADER_BUY = 0.000025 ether`、`MAX_PER_TRADE = 0.00002 ether`、
  `DAILY_CAP = 0.0002 ether`、`MIN_LEADER_WETH = 0.000015 ether`、`MAX_POSITIONS = 5`、`MAX_DRIFT_BPS = 1000`（不變）、`FEE_BPS = 30`（不變），
  新增 `REACTIVE_FUNDING = 1 ether`（lREACT）、`EXECUTOR_FUNDING = 0.0001 ether`

- [ ] **Step 1: 改數字和註解**
  檔頭的資金說明換成水龍頭後的餘額（market 0.03、follower 0.035 ETH + 2 lREACT、leader 0.01）；POOL_ETH 註明等於
  `Launchpad.MIN_ETH`、約可開 29 個池子；MAX_POSITIONS 註明一次試跑一個倉位、這一版倉位不會關閉；兩個注資常數各一行費用依據
  （spec「費用估算」：每次請求回調的 react() 約 0.0149 lREACT → 約 67 次；每次跟買回調約 0.0000021 ETH → 約 47 次）
- [ ] **Step 2: `forge test`**
  Expected: 66 passed。`test_demoNumbers_copyBuyIsBoughtWithRoomToSpare` 仍過（比例不變），4 倍 LEADER_BUY 仍是 PriceDrift
- [ ] **Step 3: Commit** `feat: halve the demo amounts and add the fee funding constants`

### Task 2: 六支腳本和 fork 演練

**Files:**
- Create: `script/01_DeployMarket.s.sol` … `script/06_LeaderBuy.s.sol`、`test/DeployScripts.t.sol`；本機 `.env`（不 commit：照範本、
  填三個帳號地址，fork 測試和模擬要用裡面的 RPC 和 LEADER）
- Modify: `.env.example` 新增（附一行說明：公開地址、不是祕密；部署地址由各腳本印出後貼上；TOKEN 每次試跑換新）：
  `FOLLOWER`、`LEADER`、`MARKET`、`FACTORY`、`LAUNCHPAD`、`ROUTER`、`REACTIVE`、`EXECUTOR`、`TOKEN`

**Interfaces:**
- Consumes: Task 1 的 DemoConfig；`Config.BASE_SEPOLIA_CHAIN_ID`、`LASNA_CHAIN_ID`、`BASE_SEPOLIA_CALLBACK_PROXY`、`BASE_SEPOLIA_WETH`
- Produces（合約名稱和 `run()` 簽名，測試直接呼叫）：
  - `DeployMarket.run() returns (V2Factory factory, Launchpad launchpad, V2Router router)`：印 FACTORY、LAUNCHPAD、ROUTER
  - `DeployReactive.run() returns (WingmanReactive reactive)`：讀 LEADER；`new WingmanReactive{ value: REACTIVE_FUNDING }(Config.BASE_SEPOLIA_CHAIN_ID, leader)`；印 REACTIVE
  - `DeployExecutor.run() returns (WingmanExecutor executor)`：讀 REACTIVE、FACTORY、LAUNCHPAD；部署（proxy、REACTIVE、WETH、FACTORY、
    LAUNCHPAD、`FEE_BPS`、`Limits` 用 DemoConfig 五個值）；`call{ value: EXECUTOR_FUNDING }` 注資（失敗就 revert）；
    `deposit{ value: DAILY_CAP }`；`approve(executor, DAILY_CAP)`；印 EXECUTOR
  - `SetExecutor.run()`：讀 REACTIVE、EXECUTOR；`setExecutor(EXECUTOR)`
  - `Launch.run() returns (address token, address pool)`：讀 LAUNCHPAD；`launch{ value: POOL_ETH }("Wingman Demo", "WDEMO")`；印 TOKEN
  - `LeaderBuy.run() returns (IWingmanExecutor.Status status, uint256 callbackGas)`：讀 LEADER、ROUTER、TOKEN、EXECUTOR、REACTIVE
    1. `vm.recordLogs()`；廣播 `router.buy{ value: LEADER_BUY }(TOKEN)`；停止廣播
    2. 在記錄的事件裡找 topic0 是 `IUniswapV2Pair.Swap.selector`、topic2 是 LEADER 的那筆，組 `LeaderSwap`（pool = emitter，四個 amount
       從 data 解；txHash 用 0；eventId = `keccak256(abi.encode(emitter, topics, data))`，每筆買單不同，固定值會讓同一次執行裡的
       第二次預演變成 Duplicate）。找不到就 `revert("rehearsal: this buy does not pay LEADER; run it with --account leader")`
    3. `vm.recordLogs()`；量 gasleft；`vm.prank(Config.BASE_SEPOLIA_CALLBACK_PROXY)`；`executor.onLeaderSwap(REACTIVE, swap)`；
       從 executor 的 `CallbackHandled` 取狀態
    4. 不是 Bought：`revert(string.concat("rehearsal: copy buy would be ", <狀態名稱>))`；是 Bought：印狀態、回調 gas、
       下一步 `bash script/trace.sh <this tx hash>`

- [ ] **Step 1: 改 .env.example、建本機 .env**
- [ ] **Step 2: 寫會失敗的測試 `test/DeployScripts.t.sol`**（`contract DeployScriptsTest is Test`）。
  `vm.setEnv` 是整個程序共用的，而 forge 平行跑測試：會設環境變數的情況全放在同一個測試函式裡依序跑
  - `test_scripts_refuseTheWrongChain`（本機鏈 31337，一般 `forge test` 就跑）：六支各一次
    `vm.expectRevert(bytes("run with --rpc-url base_sepolia"))`（02、04 是 lasna）再呼叫 `run()`
  - `test_baseSepoliaSteps_rehearseTheCopyBuy`：開頭 `vm.skip(block.chainid != Config.BASE_SEPOLIA_CHAIN_ID)`；
    `vm.deal(DEFAULT_SENDER, 1 ether)`；`vm.setEnv("LEADER", vm.toString(DEFAULT_SENDER))`、REACTIVE 設成 `makeAddr("reactive")`；
    第一段：依序跑 01 → 03 → 05 → 06，每步之後 `vm.setEnv` 下一步要的地址。斷言：
    ```solidity
    assertEq(executor.OWNER(), DEFAULT_SENDER);
    assertEq(executor._CALLBACK_SENDER(), reactive);
    assertEq(address(executor.FACTORY()), address(factory));
    assertEq(address(executor.LAUNCHPAD()), address(launchpad));
    assertEq(address(executor.WETH()), Config.BASE_SEPOLIA_WETH);
    assertEq(address(executor._SERVICE_PROVIDER()), Config.BASE_SEPOLIA_CALLBACK_PROXY);
    assertEq(address(executor).balance, DemoConfig.EXECUTOR_FUNDING);
    assertEq(IERC20(Config.BASE_SEPOLIA_WETH).allowance(DEFAULT_SENDER, address(executor)), DemoConfig.DAILY_CAP);
    assertEq(uint256(status), uint256(IWingmanExecutor.Status.Bought));
    assertGt(executor.positionOf(token), 0);
    emit log_named_uint("callback gas on the fork", callbackGas);
    ```
    第二段：對同一個 TOKEN 再跑 06 → `vm.expectRevert(bytes("rehearsal: copy buy would be Holding"))`；
    第三段：LEADER 設成 `makeAddr("someoneElse")` 再跑 06 →
    `vm.expectRevert(bytes("rehearsal: this buy does not pay LEADER; run it with --account leader"))`
  - `test_lasnaSteps_deployAndSetExecutor`：`vm.skip(block.chainid != Config.LASNA_CHAIN_ID)`；`vm.deal(DEFAULT_SENDER, 2 ether)`；
    `setEnv("LEADER", makeAddr("leader"))`、跑 02、`setEnv("EXECUTOR", makeAddr("executor"))`、跑 04。斷言 `reactive.OWNER() == DEFAULT_SENDER`、
    `reactive.LEADER() == makeAddr("leader")`、`TRADING_CHAIN_ID == 84532`、`address(reactive).balance == REACTIVE_FUNDING`、
    `reactive.executor() == makeAddr("executor")`
- [ ] **Step 3: 確認失敗**：`forge build` 因為腳本合約不存在而失敗
- [ ] **Step 4: 寫六支腳本**（照 Interfaces；06 的狀態名稱用 `string[13] memory` 照 enum 順序）
- [ ] **Step 5: 跑測試**
  - `forge test`：全部通過，兩個 fork 測試顯示 skipped
  - `forge test --match-contract DeployScriptsTest --fork-url base_sepolia -vv`：Base 那個通過，印出回調 gas
  - `forge test --match-contract DeployScriptsTest --fork-url lasna -vv`：Lasna 那個通過
- [ ] **Step 6: 用真的帳號模擬（不廣播）**：
  `forge script script/01_DeployMarket.s.sol --rpc-url base_sepolia --sender <market>`、
  `02 … --rpc-url lasna --sender <follower>`（.env 要先有 LEADER）、
  `03 … --rpc-url base_sepolia --sender <follower>`（REACTIVE、FACTORY、LAUNCHPAD 暫填任意地址，建構子不呼叫它們）。
  Expected：三個都 `SIMULATION COMPLETE`，印出 `KEY=0x…`
- [ ] **Step 7: Commit** `feat: add the numbered deploy scripts with a fork rehearsal of the copy buy`

### Task 3: `trace.sh --status`

**Files:**
- Modify: `.claude/settings.json`（`Bash(python3 script/trace.py *)` 換成 `Bash(bash script/trace.sh *)`）
- Create: `script/trace.sh`

**Interfaces:**
- `bash script/trace.sh --status`：讀 `<repo>/.env`；每項一行「名稱、數值、OK 或問題」，全部 OK 才 exit 0：
  1. Subscription：`cast rpc rnk_getFilters --rpc-url $LASNA_RPC_URL`（約 4 MB）裡有 Configs.Contract == REACTIVE（小寫比對）且 Active
  2. Reactive executor：`REACTIVE.executor()` == EXECUTOR
  3. Executor accepts REACTIVE：`EXECUTOR._CALLBACK_SENDER()` == REACTIVE
  4. Reactive funds：lREACT 餘額 > 0 且系統合約 `debt(REACTIVE)` == 0
  5. Executor funds：ETH 餘額 > 0 且 proxy `debt(EXECUTOR)` == 0
  6. Follower WETH：`OWNER()` 的 WETH 餘額和對 executor 的授權額度都 ≥ `limits()` 的 maxPerTrade

- [ ] **Step 1: 改 settings.json**
- [ ] **Step 2: 寫 trace.sh 的共用部分和 `--status`**（`set -euo pipefail`；缺 cast、jq 或 .env 變數時說清楚缺什麼；用法錯 exit 2）
- [ ] **Step 3: 驗證**：`bash -n script/trace.sh`；REACTIVE、EXECUTOR 還沒部署時跑 `--status`，要逐項回報問題、exit 1，不能當掉。
  部署 02–04 之後再跑一次要全部 OK（Task 5）
- [ ] **Step 4: Commit** `feat: add trace.sh --status for the states that stall the loop silently`

### Task 4: `trace.sh <來源 txHash>`

**Files:**
- Modify: `script/trace.sh`

- [ ] **Step 1: 實作三跳查詢**
  - 來源：Base Sepolia 的 receipt（status 要 1）→ 區塊、時間戳
  - Reactive：從 Lasna 最新區塊往回、每段 50,000 塊，查系統合約 0x8888… 的 CallbackRequest（topics：84532、REACTIVE、EXECUTOR），
    data（小寫）含來源 txHash 的那筆；這一段起點的時間戳早於來源交易就停
  - 回調：從來源區塊往後、每段 200 塊、終點夾在最新區塊，查 executor 的 CallbackHandled，用 jq 篩 topic2 == 來源 txHash；
    記住查到哪裡，下一輪接著查；狀態 = data 第二個字
  - 還沒找到的跳每 3 秒再查，最多等 `TRACE_WAIT_SECONDS`（預設 180）；查詢失敗（例如範圍超過最新區塊）等 2 秒重試，最多 3 次
  - 輸出照 spec 的示意：每跳一行（名稱、鏈、區塊、時間或 +秒數、回調加狀態名稱）加一行 explorer 連結；
    缺的跳寫 `not found after <N>s`，接著印 `--status` 的內容，exit 1
- [ ] **Step 2: 驗證錯誤處理**：拿 Task 5 的 05 發幣交易（不會有回調）跑 `TRACE_WAIT_SECONDS=10 bash script/trace.sh <hash>`，
  要印出兩跳 `not found` 和 status、exit 1。正常路徑在 Task 5 的 06 之後驗證
- [ ] **Step 3: Commit** `feat: trace one leader trade through Reactive to the callback`

### Task 5: 第一次上鏈（使用者廣播，我在每步之間模擬和檢查）

每一步：我先用 `--sender` 模擬 → 把指令和白話說明給使用者 → 使用者加 `--account <帳號> --broadcast --slow` 執行
→ 使用者把印出的 `KEY=0x…` 貼進 .env → 我跑 `--status` 或唯讀查詢確認。指令：
```
forge script script/01_DeployMarket.s.sol   --rpc-url base_sepolia --account market   --broadcast --slow
forge script script/02_DeployReactive.s.sol --rpc-url lasna        --account follower --broadcast --slow
forge script script/03_DeployExecutor.s.sol --rpc-url base_sepolia --account follower --broadcast --slow
forge script script/04_SetExecutor.s.sol    --rpc-url lasna        --account follower --broadcast --slow
forge script script/05_Launch.s.sol         --rpc-url base_sepolia --account market   --broadcast --slow
forge script script/06_LeaderBuy.s.sol      --rpc-url base_sepolia --account leader   --broadcast --slow
```
- [ ] 02 上鏈後每 5 秒查一次 `rnk_getFilters`，記下從部署區塊到 Active 花了多久
- [ ] 06 前 `--status` 全部 OK
- [ ] 06 後 `bash script/trace.sh <06 的交易雜湊>` 三跳都在、Bought；trace 不順就先從 Basescan、Reactscan 手動找三個雜湊
- [ ] 立刻把三個交易雜湊和 explorer 連結、訂閱生效時間、預演量到的回調 gas、實收費用（REACTIVE 在 Reactive 交易那一塊前後的
  lREACT 餘額差、EXECUTOR 在回調那一塊前後的 ETH 餘額差）寫進 spec 新的「實測結果」一節
- [ ] 勾掉 CLAUDE.md 的這一項；commit spec、CLAUDE.md、`broadcast/` 的部署紀錄：`docs: record the first testnet run of the copy-buy loop`

### Task 6（第一次跑通之後）: `trace.sh --recent N`

- [ ] 從 Lasna 最新區塊往回、每段 50,000 塊、最多 10 段，收集 WingmanReactive 最近 N 筆 CallbackRequest，從 payload 取出來源 txHash
  （`LeaderSwap.txHash` 在 payload 的第 68–100 byte），每筆照 Task 4 串出回調（不等待），一筆一行；最後一行印 來源 → 回調 的
  最小、中位數、最大秒數
- [ ] 驗證：`bash script/trace.sh --recent 3` 至少列出第一次上鏈那筆，延遲和 Task 4 的輸出一致
- [ ] Commit `feat: list recent copy trades and their latency in trace.sh`
