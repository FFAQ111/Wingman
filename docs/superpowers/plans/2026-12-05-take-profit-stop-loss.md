# 止盈止損 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 持倉價格碰到止盈、止損時自動賣；leader 自己砸得再深也跟得出去，被擋下的跟賣會重試；owner 能停止／恢復跟單、清除單一幣的追蹤；重新部署，在新合約上跑通跟買、止盈、跟賣三條流程。

**Architecture:** 新的 library `PoolPrice` 定義現價公式、碰線判斷和「leader 賣完後」的估算 E，WingmanReactive、executor、07 的預演共用。WingmanReactive 每個持倉的池子多記一份狀態（幣、止盈價、止損價、三個冷卻時間、止損基準和 20 秒視窗、待重試的 E）：收到 Sync 時更新止損基準，再依序檢查止盈、止損、跟賣重試，最多請求一次 `onExit`；收到 leader 的 Transfer 時用 E 當基準請求跟賣並記住 E。executor 的 `onExit` 依 kind 判斷：止盈複查現價、不看下限；止損複查現價再看下限；跟賣只看下限。

**Tech Stack:** Solidity 0.8.29（cancun、via_ir）、Foundry 1.10.1（forge-std v1.15.0）、reactive-lib-omni v0.1.0、reactive-test-lib@omni、bash + cast + jq

**Spec:** `docs/superpowers/specs/2026-12-05-take-profit-stop-loss-design.md`

**執行方式（使用者定的）：** Native，Task 1～10 連續做。Task 7 做完就交出 Fable 的審查指示（範圍：executor 的 `onExit`、WingmanReactive 的觸發邏輯、跟賣的 E 和重試、Task 6 的止損視窗），審查和 Task 8～10 同時進行；Task 11 的 Step 1～3 可以先做，Step 4（部署）等審查結果回來、該改的改完才開始。Task 11 盡量在台灣時間 20:00 前開始；Basescan 驗證卡住就先跳過，放到 README 之後補。

## Global Constraints

- `pragma solidity 0.8.29;`；import 寫成 `import { X } from "...";`；每次 commit 前跑 `forge fmt`；`forge lint` 維持沒有輸出（關掉某條 lint 時用 `// forge-lint: disable-next-line(<rule>)` 並寫明為什麼安全）
- 程式碼、註解、commit 訊息用英文；commit 訊息最後一行 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`
- immutable、constant 用 SCREAMING_SNAKE_CASE
- 跨鏈介面只定義在 `IWingmanExecutor`；事件和 struct 不改；`Status` 只往後加（這一項加 `TriggerNotMet` = 16），trace.sh 和 Rehearsal.sol 的名稱清單跟著加
- 只用 Omni API；`react()` 掛 `onlySystem`；`react()` 和回調條件不符一律 return、不 revert；owner 函式可以 revert
- 錢只能去 owner；手續費只付給 callback proxy／系統合約
- WingmanReactive 計時用 `block.timestamp`（Lasna 的時間）；`COOLDOWN = 20 seconds`；止損視窗 20 秒（同一個常數）
- demo 數字：`EXIT_SLIPPAGE_BPS = 2000`、`TAKE_PROFIT_BPS = 5000`、`STOP_LOSS_BPS = 3000`、`PUMP_ETH = 0.0003 ether`
- 繼承 ReactiveTest 的測試不能呼叫 `vm.recordLogs`、`vm.getRecordedLogs`；發事件的合約（包括測試中途才發的幣）都要 `_registerContract`
- 我不跑 `--broadcast`、`--account`、`cast send`；只跑 build、test、不廣播的 `forge script --sender <地址>`、唯讀的 cast
- 帳號地址：follower `0xc81F123eE42587FB5dCD00b6Fef3b8cC8303cdD8`、leader `0xEae4f66d262AC54eC39B7b406eed4Be7A264ECDe`、market `0x0FE907F319501Bb11c91A1711f6066b9c0Aea7bE`
- 開工前的基準：`forge test` 110 passed、2 skipped

## 寫計畫時多做的決定

- WingmanReactive 每個池子的狀態叫 `Tracked`，存在 `mapping(address pool => Tracked) public trackedOf`；`poolOf`、`reservesOf` 照舊保留。欄位由 Task 3、4、6 各加自己的；`trackedOf` 的回傳值每加一個欄位就會變，測試只透過一個輔助函式 `_tracked(pool)` 讀它
- 止損的 20 秒視窗排在最後一個合約 task（Task 6）：退路就是不做或 revert 這一個 task，前面的 task 和 EndToEnd 測試都不依賴它（Task 3 的止損基準先用「前一筆」）
- 新的 owner 事件和錯誤：`event FollowingSet(bool following)`、`event Untracked(address indexed token, address indexed pool)`；`error NotFollowing()`、`AlreadyFollowing()`、`NotTracked()`
- 測試替身 `RecordingExecutor.emitPositionOpened(token, pool, r0, r1)` 改成帶「永遠碰不到」的價格（止盈 `type(uint256).max`、止損 0），既有測試不會被新的觸發干擾；另加六個參數的版本給觸發測試用
- WingmanReactive.t.sol 的觸發測試走 test-lib 的流程（在 Base Sepolia 發 Sync → `vm.warp` → `_react`），用 `executor.exitCalls()`、`executor.lastExit()` 斷言；只有「取消訂閱後才到的事件」這類測試直接以系統合約身分呼叫 `react()`
- 這個檔案的 WETH 用 `address(1)`：排序最小，所以是每個池子的 token0；測 token1 的情況另外部署一個 WETH 是 `address(type(uint160).max)` 的 WingmanReactive
- executor 的「剛好等於止盈價」用 stdstore 把倉位的止盈價改成池子現價來測（真的交易湊不出剛好相等）
- `PUMP_ETH` 和它的 demo 數字測試放在 Task 2（測試要用），腳本在 Task 8 才用
- 08 預演的 eventId 用拉盤那筆 Sync 的 log 雜湊（和 06、07 的做法一樣）
- 退路的檢查點放在 Task 6 結束時（見該 task 最後一步）
- EndToEnd 的止損和被夾測試用一個在 leader 之前先買 `0.0005 ether` 的 holder：一次倒光，價格跌到我們均價的 0.44 倍、比倒貨前的基準少 56%（下限擋得住）；分 10 筆賣，第 4 筆越線，只比前一筆低 8.3%（立刻賣得掉）

## Review Focus

1. WETH 在 token0 還是 token1：Reactive 算現價和 E 時方向弄反，止盈止損會永遠不觸發或一直觸發 → Task 3 `test_takeProfit_withWethAsToken1`、Task 4 `test_leaderExitEstimate_withWethAsToken1`
2. 同一個池子平倉後再開倉，不能繼承舊的冷卻時間、止損基準或 E → Task 4 `test_reopenedPosition_startsWithoutOldState`（Task 6 再補視窗）
3. Reactive 和 executor 在線上剛好相等時判斷不一致，每次冷卻結束都白付回調費 → Task 1 `test_lines_countTheBoundaryAsReached`、Task 2 `test_exit_takeProfitExactlyAtTheLine_sells`、Task 3 `test_syncAtTheTakeProfitLine_requestsTakeProfitWithThatSync`
4. 一筆 Sync 請求兩次出場，第二個 eventId 相同、被當成 Duplicate → Task 4 `test_oneSync_requestsAtMostOneExit`
5. 取消訂閱生效前才送到的事件（Sync、Swap、PositionClosed）不能讓舊狀態復活或重複取消訂閱 → Task 3 `test_positionClosed_lateSyncRequestsNothing`、Task 5 `test_stopFollowing_lateSwapIsNotCopied`、`test_positionClosedAfterUntrack_doesNotUnsubscribeAgain`

---

### Task 1: PoolPrice library

**Files:**
- Create: `src/libraries/PoolPrice.sol`、`test/PoolPrice.t.sol`

**Interfaces:**
- Produces（`library PoolPrice`，全部 `internal pure`）：
  - `uint256 internal constant Q112 = 2 ** 112;`
  - `spot(uint256 wethReserve, uint256 tokenReserve) returns (uint256)`：`wethReserve * Q112 / tokenReserve`；tokenReserve 是 0 回傳 `type(uint256).max`。呼叫者傳的是 uint112 範圍的儲備量
  - `atOrAbove(uint256 price, uint256 line) returns (bool)` = `price >= line`；`atOrBelow(uint256 price, uint256 line) returns (bool)` = `price <= line`
  - `wethIsToken0(address weth, address token) returns (bool)` = `weth < token`
  - `sides(uint256 reserve0, uint256 reserve1, bool wethIs0) returns (uint256 wethReserve, uint256 tokenReserve)`
  - `inPoolOrder(uint112 wethReserve, uint112 tokenReserve, bool wethIs0) returns (uint112 reserve0, uint112 reserve1)`
  - `afterSale(uint112 wethReserve, uint112 tokenReserve, uint256 tokensIn) returns (uint112 wethAfter, uint112 tokenAfter)`：
    tokensIn 先封頂在 `type(uint112).max`，`tokenAfter = min(tokenReserve + tokensIn, type(uint112).max)`；
    `wethAfter = tokenAfter == 0 ? 0 : wethReserve * tokenReserve / tokenAfter`，是 0 就改成 1。前提 tokensIn > 0（NatSpec 寫明）

- [ ] **Step 1: 寫會失敗的測試**（`test/PoolPrice.t.sol`，`contract PoolPriceTest is Test`）
  - `test_spot_isWethPerTokenUnitTimes2To112`：`spot(1e15, 1e27) == 1e15 * 2 ** 112 / 1e27`
  - `test_spot_withNoTokensIsTheHighestPrice`：`spot(1, 0) == type(uint256).max`；`spot(0, 5) == 0`
  - `test_lines_countTheBoundaryAsReached`：`atOrAbove(5, 5)`、`atOrBelow(5, 5)` 成立；`atOrAbove(4, 5)`、`atOrBelow(6, 5)` 不成立
  - `test_sides_andPoolOrder_roundTrip`：`sides(7, 9, true) == (7, 9)`、`sides(7, 9, false) == (9, 7)`；`inPoolOrder(7, 9, false) == (9, 7)`
  - `test_afterSale_isTheConstantProductWithoutFee`：`afterSale(1e15, 1e27, 1e26) == (1e15 * 1e27 / 11e26, 11e26)`
  - `testFuzz_afterSale_neverAboveARealV2Sale(uint112 w, uint112 t, uint112 x)`：`w` bound 到 `[1e6, 1e30]`、`t` 到 `[1e6, 2 ** 100]`、`x` 到 `[1, 2 ** 100]`；真實 V2 賣出（含 0.3% 手續費）`out = x * 997 * w / (t * 1000 + x * 997)`；斷言 `wethAfter <= w - out`、`tokenAfter == t + x`
  - `test_afterSale_capsAnOversizedSale`：`afterSale(1e15, 1e27, type(uint256).max)` 不 revert、`tokenAfter == type(uint112).max`、`wethAfter == 1e15 * 1e27 / type(uint112).max`
  - `test_afterSale_withoutReservesIsAnEmptyBenchmark`：`afterSale(0, 0, 5e24) == (1, 5e24)`
- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract PoolPriceTest`
  Expected: 編譯失敗（沒有 PoolPrice）
- [ ] **Step 3: 實作 `src/libraries/PoolPrice.sol`**。NatSpec 寫明：價格是 UQ112x112；兩邊共用同一個公式和同一個「剛好等於算碰到」的定義；afterSale 不扣手續費，所以只會比真的賣完更悲觀（下限只會變鬆）、wethAfter 至少 1 是為了讓基準永遠不是 0。uint112 轉型需要 lint 註解
- [ ] **Step 4: 跑測試**
  Run: `forge test --match-contract PoolPriceTest`
  Expected: 8 passed
- [ ] **Step 5: fmt、lint、commit** `feat: add the shared pool price math`

### Task 2: executor 依 kind 出場、TriggerNotMet

**Files:**
- Modify: `src/interfaces/IWingmanExecutor.sol`、`src/WingmanExecutor.sol`、`script/Rehearsal.sol`、`script/trace.sh`（只改 `STATUS_NAMES`）、`script/DemoConfig.sol`、`test/WingmanExecutor.t.sol`

**Interfaces:**
- Consumes: Task 1 的 `PoolPrice`
- Produces:
  - `IWingmanExecutor.Status` 最後加 `TriggerNotMet`（16）
  - `onExit` 的判斷順序照 spec「executor：onExit」第 1～7 步
  - `_quoteSale(address token, uint256 tokens) private view returns (address pool, bool wethIs0, uint256 wethOut, uint256 price)`：多回傳現價（`PoolPrice.spot`）；closePosition 不用它
  - `DemoConfig.PUMP_ETH = 0.0003 ether`
  - executor 的私有 `Q112` 拿掉，改用 `PoolPrice.Q112`

- [ ] **Step 1: 寫會失敗的測試**（`test/WingmanExecutor.t.sol` 的 exiting 段落）

新增輔助函式：
- `_exitAs(IWingmanExecutor.ExitKind kind, address token, address pool) internal returns (IWingmanExecutor.Exit memory)`：同 `_exitAt`（自己的 eventId、池子現在的儲備量），只差 kind；`_exitAt` 改成呼叫它（LeaderExit）
- `_pump(address token, uint256 eth) internal`：`hoax(market, eth)` 後 `router.buy{ value: eth }(token, 0)`
- `_dump(address token, uint256 tokens) internal`：`deal(token, market, tokens)`，market approve router 後 `router.sell(token, 0)`

測試池子是 `POOL_ETH`（1 ether），跟買 0.005 ether（`_testLimits`）。止盈 +50%：`_pump(token, 0.3 ether)` 會越線；止損 −30%：`_dump(token, 5e26)`（池子代幣的一半）會越線。

- `test_exit_takeProfitAboveTheLine_sellsWithoutAFloor`：跟買、`_pump`；Exit 是 TakeProfit，payload 的儲備量改成 WETH 那邊 ×10（基準遠高於現價）→ Exited、follower 收到 `_v2AmountOut(tokens, tokenReserve, wethReserve)`
- `test_exit_takeProfitBelowTheLine_isTriggerNotMet`：跟買、不拉盤 → TriggerNotMet；倉位、openPositions、follower 的 WETH 不變；之後 `_pump` 再送一個新的 TakeProfit → Exited
- `test_exit_takeProfitExactlyAtTheLine_sells`：跟買；用 stdstore 把 `positionOf(token)` 的止盈價寫成 `PoolPrice.spot(wethReserve, tokenReserve)`（池子現價）→ Exited；再開一個倉位，寫成現價 + 1 → TriggerNotMet
- `test_exit_stopLossBelowTheLine_sellsWithinTheFloor`：跟買、`_dump`；StopLoss，payload 是 dump 後的儲備量 → Exited
- `test_exit_stopLossBelowTheFloor_isExitSlippage`：跟買、記下 dump 前的儲備量、`_dump`；StopLoss，payload 是 dump 前的儲備量 → ExitSlippage、倉位不動
- `test_exit_stopLossAboveTheLine_isTriggerNotMet`：跟買、不 dump → TriggerNotMet、倉位不動
- `test_exit_benchmarkRoundingToZero_stillSells`：跟買；LeaderExit，payload 用 `PoolPrice.inPoolOrder(1, type(uint112).max, wethIs0)`（最悲觀的 E，基準量算出來是 0）→ Exited
- `test_exit_oneReserveZero_isExitSlippage`：LeaderExit，只把 WETH 那邊設成 0 → ExitSlippage（原本的 `test_exit_withoutBenchmark_doesNotSell` 保留）
- `test_demoNumbers_pumpCrossesTheTakeProfit`：`_demoLimits()`、`_launch(DemoConfig.POOL_ETH)`、leader 買 `LEADER_BUY`、跟買、`_pump(token, DemoConfig.PUMP_ETH)`；TakeProfit → Exited；follower 拿回的 WETH `> DemoConfig.MAX_PER_TRADE * 3 / 2`；`console2.log` 印出拿回多少（spec 估 0.0000327）
- 改寫 `test_demoNumbers_leaderExitIsFollowed`：基準改成 E = `PoolPrice.afterSale`（leader 賣出前的儲備量、leader 的餘額），照 WETH 方向排回池子順序；leader 賣光後送出 → Exited，斷言實際拿到 `>=` 用 E 算出的基準量；印出 gas。拿掉原本「下限比實測少 100 bps 就被擋」那段
- 改寫 `test_demoNumbers_exitSlippageDefaultCoversFourTimesTheLeader` 為 `test_demoNumbers_fourTimesDumpIsFollowedAgainstTheEstimate`：4 倍倒貨；用 E 當基準 → Exited；`vm.snapshotState` 回到倒貨前，用賣出前的儲備量當基準、exitSlippageBps 設 1000 → ExitSlippage（舊的基準會擋下）。拿掉「預設值 = 這個情境進位」的斷言

- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract WingmanExecutorTest`
  Expected: 編譯失敗（沒有 `TriggerNotMet`、`PUMP_ETH`）
- [ ] **Step 3: 實作**：`Status` 加 `TriggerNotMet` 和 NatSpec（止盈或止損的回調抵達時，現價已經回到線的另一邊）；Exit 的 `reserve0`/`reserve1` 註解改成「下限的基準：LeaderExit 是 leader 賣完後的估算、StopLoss 是止損規則留住的價格、TakeProfit 是觸發的那筆 Sync（不用來算下限）」；`onExit` 的 `@dev`、`_exit` 照 spec；`Limits.exitSlippageBps` 註解改成「LeaderExit、StopLoss 的下限；100% = 一定賣」；DemoConfig 加 `PUMP_ETH`（註解：demo 跟買後 market 買這麼多，價格到均價約 1.68 倍、越過 +50% 止盈；來源是 `test_demoNumbers_pumpCrossesTheTakeProfit`），`EXIT_SLIPPAGE_BPS` 的註解改寫成 spec「Demo 數字」第三點的理由，TAKE_PROFIT_BPS、STOP_LOSS_BPS 拿掉「Provisional」
- [ ] **Step 4: 狀態名稱**：`Rehearsal.statusName` 改成 `string[17]`、加 `"TriggerNotMet"`；trace.sh 的 `STATUS_NAMES` 加 `TriggerNotMet`
- [ ] **Step 5: 跑全部測試**
  Run: `forge test`
  Expected: 全部通過（110 + 8 + 這一步新增的 9 個 = 127 passed、2 skipped；改寫的兩個不算新增）
- [ ] **Step 6: fmt、lint、commit** `feat: check the trigger price on take-profit and stop-loss exits`

### Task 3: WingmanReactive：WETH、每個池子的狀態、止盈止損觸發和冷卻

**Files:**
- Modify: `src/WingmanReactive.sol`、`test/mocks/RecordingExecutor.sol`、`test/WingmanReactive.t.sol`、`test/EndToEnd.t.sol`（建構子）、`script/02_DeployReactive.s.sol`（建構子帶 `Config.BASE_SEPOLIA_WETH`）

**Interfaces:**
- Consumes: Task 1 的 `PoolPrice`
- Produces:
  - `constructor(uint256 tradingChainId, address leader, address weth)`；`address public immutable WETH`；weth 是 0 → `ZeroAddress()`
  - `uint256 public constant COOLDOWN = 20 seconds;`
  - `struct Tracked { address token; uint32 takeProfitAt; uint32 stopLossAt; uint256 takeProfitPrice; uint256 stopLossPrice; }`、`mapping(address pool => Tracked) public trackedOf`。`token` 不是 0 就是在追蹤中（取代 `reservesOf[pool].reserve0 != 0`）
  - `_untrack(address token, address pool) private`：刪 `poolOf`、`reservesOf`、`trackedOf`，取消 Sync 訂閱（參數和訂閱時相同）。`_onPositionClosed` 只在 `trackedOf[pool].token != address(0)` 時呼叫它
  - `_onSync`：照 spec 的 Sync 那一列，但這一個 task 的止損基準是「這筆之前記錄的儲備量」（Task 6 換成視窗規則），也還沒有第 ③ 項（Task 4）
  - `RecordingExecutor.emitPositionOpened(address token, address pool, uint112 r0, uint112 r1)` 改發止盈 `type(uint256).max`、止損 0；新增 `emitPositionOpened(address token, address pool, uint112 r0, uint112 r1, uint256 takeProfitPrice, uint256 stopLossPrice)`

- [ ] **Step 1: 改測試的建構方式**：`_deployReactive(leader_)` 改成 `_deployReactive(leader_, weth_)`（`address internal constant WETH_FIRST = address(1)`，setUp 和既有測試都用它）；建構子相關測試帶 WETH；`_openedData(r0, r1)` 改成止盈 max、止損 0，新增 `_openedData(r0, r1, takeProfitPrice, stopLossPrice)` 和對應的 `_open`。新增：
  - `uint256 internal constant TOKENS = 1e27;`、`_reserves(uint256 milli) internal pure returns (uint112, uint112)` = `(uint112(milli * 1e15), uint112(TOKENS))`（WETH 是 token0；milli 1000 代表價格 1.0）
  - `_syncAt(uint256 milli) internal returns (IReactive.LogRecord memory)`：在 Base Sepolia 由 `pool` 發這個價格的 Sync、`_react(FeeMode.Subsidized)`，回傳 test-lib 給它的 LogRecord（`_syncRecord` 算出來的，eventId 用）
  - `_assertLastExit(IReactive.LogRecord memory log, uint256 benchMilli, IWingmanExecutor.ExitKind kind)`：`executor.lastExit()` 的 eventId = `keccak256(abi.encode(log))`、token、儲備量 = `_reserves(benchMilli)`、kind
  - `_openAt(uint256 milli, uint256 takeProfitPrice, uint256 stopLossPrice)`：用 `_reserves(milli)` 的兩個值和這兩個價格呼叫六個參數的 `_open`，再 `_react` 一次讓 Sync 訂閱生效；`_line(uint256 milli)` = `PoolPrice.spot(milli * 1e15, TOKENS)`。下面寫的 `_openAt(1000, 1500, 700)` 指 `_openAt(1000, _line(1500), _line(700))`；「碰不到」的版本是 `_openAt(1000, type(uint256).max, 0)`
  - `_tracked(address pool)`：讀 `trackedOf(pool)`，回傳 `WingmanReactive.Tracked memory`（之後的 task 加欄位時只改這裡）
- [ ] **Step 2: 寫會失敗的測試**
  - `test_constructor_refusesZeroWeth`
  - `test_positionOpened_recordsTheExitPrices`：`trackedOf(pool)` 的 token、止盈價、止損價和 PositionOpened 帶的一樣，兩個時間是 0
  - `test_syncAtTheTakeProfitLine_requestsTakeProfitWithThatSync`：`_openAt(1000, 1500, 700)`；`_syncAt(1499)` → `exitCalls() == 0`；`_syncAt(1500)`（剛好等於）→ `exitCalls() == 1`，`_assertLastExit(log, 1500, TakeProfit)`
  - `test_syncAtTheStopLossLine_requestsStopLossFromThePriceBefore`：`_openAt(1000, 1500, 700)`；`_syncAt(720)` → 沒請求；`_syncAt(700)` → `_assertLastExit(log, 720, StopLoss)`
  - `test_takeProfit_waitsOutItsCooldown`：越線請求一次；`vm.warp(+19)` 再越線 → 沒請求；`vm.warp(+1)` 再越線 → 第二次請求
  - `test_stopLoss_hasItsOwnCooldown`：止盈剛請求過；`vm.warp(+5)`、`_syncAt(500)` → 止損照樣請求（`exitCalls() == 2`、kind StopLoss）
  - `test_takeProfit_withWethAsToken1`：部署 WETH 是 `address(type(uint160).max)` 的 WingmanReactive（setExecutor、註冊），開倉的儲備量照池子順序是 `(TOKENS, 1e18)`，止盈線 `PoolPrice.spot(1.5e18, TOKENS)`；Sync `(TOKENS, 1.4e18)` → 不請求（方向弄反的話會把 1e27 當成 WETH、算出極高的價格而觸發）；Sync `(TOKENS, 1.5e18)` → TakeProfit，payload 照池子順序
  - `test_positionClosed_lateSyncRequestsNothing`：擴充既有的 `test_positionClosed_unsubscribesWithTheSameArguments`：`trackedOf(pool).token == address(0)`；之後直接送一筆碰到止盈線的 Sync → 不請求（`vm.expectCall(..., 0)`）
  - `test_syncWithAZeroReserve_doesNotRevert`：開倉後直接以系統合約送 `(0, TOKENS)` 和 `(1e18, 0)` 的 Sync → 不 revert、不請求
  - `test_react_gasStaysFarBelowTheCap` 多量一條路徑：碰到止盈線、請求 TakeProfit 的 Sync，`assertLt(..., 300_000)`
- [ ] **Step 3: 跑測試確認失敗**
  Run: `forge test --match-contract WingmanReactiveTest`
  Expected: 編譯失敗（建構子參數、`trackedOf`）
- [ ] **Step 4: 實作**。`uint32(block.timestamp + COOLDOWN)` 加 lint 註解（2106 年前不會溢位）。contract 的 NatSpec 改寫：它也盯著持倉池子的價格，碰到止盈止損就請 executor 賣
- [ ] **Step 5: 改 EndToEnd setUp 和 02**：建構子第三個參數分別是 `address(weth)`、`Config.BASE_SEPOLIA_WETH`
- [ ] **Step 6: 跑全部測試**
  Run: `forge test`
  Expected: 全部通過、2 skipped
- [ ] **Step 7: fmt、lint、commit** `feat: request take-profit and stop-loss exits from the pool's Syncs`

### Task 4: 跟賣的基準 E 和重試

**Files:**
- Modify: `src/WingmanReactive.sol`、`test/WingmanReactive.t.sol`

**Interfaces:**
- Consumes: Task 1 的 `afterSale`、`inPoolOrder`；Task 3 的 `Tracked`、`COOLDOWN`、`_tracked`
- Produces: `Tracked` 多 `uint32 leaderExitAt` 和 `Reserves leaderExit`（E，照池子順序；0 表示沒有）。`_onTransfer`：E = `afterSale`（記錄的儲備量轉成 WETH／代幣、轉出數量），請求 LeaderExit 帶 E、記住 E、`leaderExitAt = now + COOLDOWN`；每筆都請求，第二筆取代 E。`_onSync` 第 ③ 項：有 E、時間到了、`atOrAbove(price, spot(E))` → LeaderExit 帶同一個 E

- [ ] **Step 1: 寫會失敗的測試**（E 在測試裡用同一個 library 算：`_estimate(uint256 milli, uint256 amount)` 回傳 `PoolPrice.afterSale(uint112(milli * 1e15), uint112(TOKENS), amount)`，WETH 是 token0 所以就是池子順序）
  - 改寫 `test_leaderTransferOfHeldToken_requestsExitWithRecordedReserves` 為 `test_leaderTransfer_requestsExitAgainstTheSaleEstimate`：轉出 1e25 → payload 的儲備量是 `_estimate(開倉價格, 1e25)`，不是記錄的儲備量
  - 改寫 `test_syncAfterPositionOpened_updatesTheExitBenchmark`：E 從最新那筆 Sync 算
  - `test_blockedLeaderExit_retriesOnceThePriceIsBackAtTheEstimate`：`_openAt(1000, type(uint256).max, 0)`（止盈止損都不會碰到）；轉出 1e26 → 請求 1；E 的價格約 0.83（`spot(E)`）；+5 `_syncAt(900)` → 冷卻中，不請求；+25 `_syncAt(700)` → 低於 E，不請求；+25 `_syncAt(900)` → 請求 2，kind LeaderExit、儲備量 = 同一個 E、eventId 是這筆 Sync
  - `test_secondLeaderTransfer_replacesTheEstimate`：轉出兩次，第二次的 payload 和之後重試用的都是第二個 E
  - `test_leaderTransferToAnotherWallet_stillRequestsAnExit`：池子價格沒動、收款人是 leader 的另一個錢包 → 照樣請求，基準是 E（比記錄的儲備量低）
  - `test_leaderTransferWithoutRecordedReserves_requestsAnExitWithoutAFloor`：直接送儲備量是 0 的 PositionOpened，再送 leader 轉出 → 不 revert，請求的儲備量是 `(1, 轉出數量)`
  - `test_hugeLeaderTransfer_doesNotRevert`：轉出 `type(uint256).max` → 請求，代幣那邊是 `type(uint112).max`
  - `test_oneSync_requestsAtMostOneExit`：止盈線 1500、E 待重試、冷卻已過；`_syncAt(1600)` → 只多一個請求，kind 是 TakeProfit
  - `test_leaderExitEstimate_withWethAsToken1`：WETH 是 `address(type(uint160).max)` 的 WingmanReactive；E 的 WETH 那邊在 reserve1
  - `test_reopenedPosition_startsWithoutOldState`：擴充既有的 `test_reopenedPosition_isTrackedAgain`。`_openAt(1000, 1500, 700)`，依序：`_syncAt(1600)`（止盈冷卻中）、leader 轉出（有 E）、`_syncAt(690)`（止損冷卻中）；PositionClosed 後再開倉：`_tracked(pool)` 的三個時間和 E 都是 0，`_syncAt(1600)` 馬上請求 TakeProfit
  - `test_react_gasStaysFarBelowTheCap` 多量跟賣重試那條路徑
- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract WingmanReactiveTest`
  Expected: 新的和改寫的測試失敗（payload 還是記錄的儲備量、沒有重試）
- [ ] **Step 3: 實作**。NatSpec 寫明：E 是 leader 這筆賣完後的估算（不扣手續費，只會偏低）；Reactive 不需要知道跟賣被擋，成交的話 PositionClosed 會在冷卻結束前清掉追蹤
- [ ] **Step 4: 跑全部測試**
  Run: `forge test`
  Expected: 全部通過、2 skipped
- [ ] **Step 5: fmt、lint、commit** `feat: benchmark the leader exit after the leader's own sale and retry it`

### Task 5: owner 函式：停止／恢復跟單、untrack

**Files:**
- Modify: `src/WingmanReactive.sol`、`test/WingmanReactive.t.sol`

**Interfaces:**
- Consumes: Task 3 的 `_untrack`
- Produces:
  - `bool public following`（建構子設 true）；`stopFollowing() external onlyOwner`（不在跟 → `NotFollowing()`）、`resumeFollowing() external onlyOwner`（已經在跟 → `AlreadyFollowing()`）；取消和重新訂閱用和建構子完全相同的參數（抽成兩個 private 函式，建構子也呼叫）；都發 `FollowingSet(bool)`
  - `_onSwap` 開頭：`following` 是 false 就 return
  - `untrack(address token) external onlyOwner`：`poolOf[token]` 是 0 → `NotTracked()`；否則 `_untrack`、發 `Untracked(token, pool)`

- [ ] **Step 1: 寫會失敗的測試**
  - `test_stopFollowing_unsubscribesTheLeaderSwapsWithTheSameArguments`：`vm.expectCall` unsubscribe，參數同 `test_constructor_subscribesToLeaderSwapsOnAnyPool`；`following() == false`；發 `FollowingSet(false)`
  - `test_stopFollowing_lateSwapIsNotCopied`：停止後直接以系統合約送一筆 leader 買單 → 不請求
  - `test_resumeFollowing_subscribesAgainAndCopies`：`vm.expectCall` subscribe（相同參數）；之後 leader 買 → `_react` → 請求跟買
  - `test_followingSwitches_onlyOwner_andRefuseRepeats`：陌生人 → `NotOwner`；連續兩次 stop → `NotFollowing`；在跟的時候 resume → `AlreadyFollowing`
  - `test_untrack_clearsTrackingAndUnsubscribesTheSync`：`vm.expectCall` unsubscribe（`_syncSubscriptionCall` 的參數）；`poolOf`、`reservesOf`、`_tracked(pool)` 清空；發 `Untracked`；之後 leader 轉出、碰到止盈線的 Sync → 不請求
  - `test_untrack_onlyOwner_andOnlyTracked`：陌生人 → `NotOwner`；沒在追蹤的幣 → `NotTracked`
  - `test_positionClosedAfterUntrack_doesNotUnsubscribeAgain`：untrack 之後直接送 PositionClosed → `vm.expectCall(..., unsubscribe, 0)`
- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract WingmanReactiveTest`
  Expected: 編譯失敗（沒有這些函式）
- [ ] **Step 3: 實作**。NatSpec：stopFollowing 只停跟買，持倉照常出場；untrack 是漏掉 PositionClosed 時用，倉位其實還開著的話之後要自己平倉
- [ ] **Step 4: 跑全部測試**
  Run: `forge test`
  Expected: 全部通過、2 skipped
- [ ] **Step 5: fmt、lint、commit** `feat: let the owner stop and resume following and untrack a token`

### Task 6: 止損基準的 20 秒視窗（退路：做不完就拿掉）

**Files:**
- Modify: `src/WingmanReactive.sol`、`test/WingmanReactive.t.sol`

**Interfaces:**
- Consumes: Task 3 的 `Tracked`、`_onSync`、測試輔助函式；Task 4 的 `test_reopenedPosition_startsWithoutOldState`
- Produces: `Tracked` 多三個欄位：止損基準（`Reserves stopLossBench`）、視窗開始時間（`uint32 windowStart`，0 = 價格在線上）、視窗最高價（`Reserves windowMax`）。更新規則照 spec「止損基準怎麼更新」四條，在比價之前做；StopLoss 的 payload 改帶 `stopLossBench`

- [ ] **Step 1: 寫會失敗的測試**（全部 `_openAt(1000, 1500, 700)` 開始；時間用 `vm.warp(start + n)`，`start` 是開倉時的 `block.timestamp`）

```solidity
/// The review's sequence: a dip and buy-back in one transaction starts the stop loss's cooldown, a deep dump lands
/// just before it ends, and a small trade follows. The request then still carries the price before the dump.
function test_stopLoss_whiteTriggerThenLateDump_keepsThePriceBeforeTheDump() public {
    uint256 start = block.timestamp;
    _syncAt(690); // crosses: requested against 1000
    _syncAt(1000); // bought back in the same transaction: back above the line
    vm.warp(start + 19);
    _syncAt(300); // crosses again; the cooldown holds the request
    assertEq(executor.exitCalls(), 1);
    vm.warp(start + 20);
    IReactive.LogRecord memory trade = _syncAt(300);
    assertEq(executor.exitCalls(), 2);
    _assertLastExit(trade, 1000, IWingmanExecutor.ExitKind.StopLoss);
}

/// The only test that tells the window's highest price from "switch to the current price after 20 s": a dip held
/// under the line for 20 s, then a deep dump just before the trade that ends the window.
function test_stopLoss_shallowHoldThenDeepDump_needsTheDumpToStand() public {
    uint256 start = block.timestamp;
    _syncAt(690); // crosses: requested against 1000, window opens at 690
    vm.warp(start + 19);
    _syncAt(300); // inside the window, below its highest price
    vm.warp(start + 20);
    IReactive.LogRecord memory first = _syncAt(300); // window ends: the benchmark is 690, not 300
    _assertLastExit(first, 690, IWingmanExecutor.ExitKind.StopLoss);
    vm.warp(start + 40);
    IReactive.LogRecord memory second = _syncAt(300); // 300 stood through a whole window
    _assertLastExit(second, 300, IWingmanExecutor.ExitKind.StopLoss);
}
```
- `test_stopLoss_buyInsideTheWindowRaisesTheBenchmark`：`_syncAt(500)`（跌破，請求的基準 1000）→ +10 `_syncAt(650)` → +15 `_syncAt(520)` → +20 `_syncAt(550)` → 請求的基準是 650（只看前一筆的話會是 520）
- `test_stopLoss_realCrash_followsAfterAWindow`：`_syncAt(300)`（請求的基準 1000）→ +5 `_syncAt(310)` → +12 `_syncAt(300)` → +21 `_syncAt(290)` → 請求的基準是 310
- `test_stopLoss_backAboveTheLine_startsOver`：`_syncAt(690)`（基準 1000）→ +5 `_syncAt(800)` → +30 `_syncAt(690)` → 請求的基準是 800
- 既有的 `test_syncAtTheStopLossLine_requestsStopLossFromThePriceBefore`（慢慢跌破）不改，照樣要過
- `test_stopLoss_windowRollsWhileTheStopLossCoolsDown`（使用者審計畫時補的）：視窗要在每一筆 Sync 都檢查，不能只在送請求時才換。順序（+N 是離開倉的秒數）：0 `_syncAt(690)`、`_syncAt(1000)`（白觸發）→ +10 `_syncAt(300)` → +20 `_syncAt(310)`：請求的基準 1000，冷卻到 +40 → +30 `_syncAt(300)`：視窗在這裡換（基準變 310），不請求 → +35 `_syncAt(400)` → +40 `_syncAt(290)`：請求的基準是 310（只在送請求時才換視窗的寫法會給 400）
- `test_reopenedPosition_startsWithoutOldState` 多斷言：再開倉後視窗開始時間、止損基準、視窗最高價都是 0
- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract WingmanReactiveTest --match-test stopLoss`
  Expected: whiteTrigger、shallowHold、buyInside、realCrash、windowRolls 五個失敗（基準還是前一筆）；backAboveTheLine 本來就會過，它守的是「回到線上要清掉視窗」
- [ ] **Step 3: 實作**：`_onSync` 在比價和冷卻判斷之前更新止損基準（每一筆 Sync 都更新，不管會不會送請求）；StopLoss 用 `stopLossBench`。NatSpec 寫一句為什麼：止損要賣在某個低價，那個價格得在線下撐滿一個視窗
- [ ] **Step 4: 跑全部測試**
  Run: `forge test`
  Expected: 全部通過、2 skipped
- [ ] **Step 5: fmt、lint、commit** `feat: hold the stop-loss floor at a price that stood for a window`
- [ ] **Step 6: 退路檢查點**（spec「已決定」的退路）：這個 task 的測試過不了、或時間不夠，就不 commit（已 commit 就 `git revert`），Task 10 在已知限制寫上「先白觸發一次、冷卻結束前深砸，可以繞過止損的下限」；設計文件的「做法」「已決定」「已知限制」裡講視窗的地方一併標成「沒做（退路）」，README 之後照它寫；並告訴使用者。前面的 task 和 Task 7 都不依賴它

### Task 7: EndToEnd：止盈、止損、跟賣重試、停止跟單

**Files:**
- Modify: `test/EndToEnd.t.sol`

**Interfaces:**
- Consumes: Tasks 2～5；`DemoConfig.PUMP_ETH`（不依賴 Task 6）
- Produces: 新增輔助函式
  - `_copied(address token)`：`_leaderBuys(token)`、`_react` 兩次（跟買、PositionOpened）
  - `_trade(address account, address token, uint256 eth)`：在 Base Sepolia 由 `account` 用 router 買
  - `_sellAs(address account, address token, uint256 tokens)`：`account` 把 `tokens` 轉給新地址 `makeAddr(...)`，那個地址 approve router 後 `router.sell(token, 0)`（router 只會賣光餘額）
  - `_holderBuysFirst(address token)`：在 leader 之前，`holder` 先用 router 買 `HOLDER_BUY = 0.0005 ether`（之後拿來砸盤）

- [ ] **Step 1: 寫測試**（每個都用 DemoConfig 的數字；`_handled()` 讀狀態）
  - `test_takeProfit_isTakenAfterThePriceRises`：`_copied`；market `_trade(PUMP_ETH)`；`_react` → Exited；follower 的 WETH 比跟買前多（拿回的 > 付出的）；再 `_react` → `poolOf(token) == address(0)`
  - `test_stopLoss_slowSlide_isFollowedAtOnce`：`_holderBuysFirst`；`_copied`；holder 把代幣分 10 等份，一份一份 `_sellAs`，每份之後 `_react`；越線的那一輪（估計第 4 份，比前一筆低約 8%）Exited
  - `test_stopLoss_crash_waitsForAPriceThatStood`：`_holderBuysFirst`；`_copied`；holder 一次賣光（跌到均價約 0.44 倍）→ `_react` → ExitSlippage；`vm.warp(+21)`；別人買 0.00001 ether（仍在線下）→ `_react` → Exited
  - `test_stopLoss_huntIsBlocked_andThePositionStays`：`_holderBuysFirst`；`_copied`；holder 一次賣光 → `_react` → ExitSlippage；holder 用賣得的 ETH 全部買回（回到線上）→ `_react` → 沒有請求；倉位還在
  - `test_leaderDeepDump_isStillFollowed`：leader 買 4 次（我們跟第一次，其餘 Holding），一次賣光 → Exited（審查的例子：舊的基準會被擋）
  - `test_sandwichedLeaderExit_retriesOnceThePriceIsBack`：開倉前把 stopLossBps 設成 10,000（只看跟賣）；`_holderBuysFirst`；`_copied`；leader 賣光、holder 接著一次賣光，同一輪 `_react` → ExitSlippage；holder 用賣得的 ETH 買回 → `_react` → 沒有請求（冷卻中）；`vm.warp(+21)`；別人買 0.00002 ether（讓價格確定回到 E 以上：holder 來回付的手續費會讓價格略低於 E）→ `_react` → Exited
  - `test_leaderMovesTokensToAnotherWallet_isStillFollowed`：leader 把全部轉給自己另一個地址 → Exited
  - `test_stopFollowing_thenResume`：follower 在 Lasna `stopFollowing()`；leader 買 → `_react` → 沒有跟買；`resumeFollowing()`；leader 買另一個幣 → Bought
- [ ] **Step 2: 跑測試**
  Run: `forge test --match-contract EndToEndTest`
  Expected: 全部通過。有失敗就先找原因再改（不是測試寫錯就是前面的 task 有漏洞）
- [ ] **Step 3: 跑全部測試、fmt、lint、commit** `test: follow take profit, stop loss and a retried leader exit through the loop`
- [ ] **Step 4: 交出 Fable 的審查指示**（`.superpowers/sdd/2026-12-05-take-profit-stop-loss/review-brief.md`，貼給使用者轉交）：範圍是 `onExit`（依 kind 的判斷、下限、TriggerNotMet）、WingmanReactive 的 `_onSync`／`_onTransfer`（止盈止損觸發、冷卻、E 和重試、止損視窗）、owner 函式；附 spec 和這份計畫的路徑、commit 範圍、要特別看的問題（同一組儲備量兩邊判斷是否一致、方向、eventId 重複、冷卻和視窗的時間、錢只去 owner）；Fable 只讀、只列問題，跑測試用自己的 `--out`、`--cache-path`

### Task 8: 腳本：07 用 E、新增 08、部署腳本測試

**Files:**
- Modify: `script/07_LeaderSell.s.sol`、`script/Rehearsal.sol`（註解）、`test/DeployScripts.t.sol`
- Create: `script/08_MarketPump.s.sol`

**Interfaces:**
- Consumes: Task 1 的 `afterSale`、`inPoolOrder`、`wethIsToken0`；Task 2 的 `TriggerNotMet`、`PUMP_ETH`；Task 3 的建構子
- Produces:
  - 07：預演的 Exit 儲備量 = `afterSale`（賣出前池子的儲備量、`IERC20(token).balanceOf(leader)`），排回池子順序。contract 的 NatSpec 改寫
  - `contract MarketPump is Script`，`run() external returns (IWingmanExecutor.Status status, uint256 callbackGas)`：要在 Base Sepolia（否則 `"run with --rpc-url base_sepolia"`）；讀 `LEADER`、`ROUTER`、`TOKEN`、`EXECUTOR`、`REACTIVE`；廣播 `router.buy{ value: DemoConfig.PUMP_ETH }(token, 0)`；從 log 找這筆的 Swap，收款人是 LEADER → `revert("rehearsal: this buy pays LEADER, which the executor would copy; run it with --account market")`；用池子那筆 Sync 組 `Exit{ eventId: keccak256(abi.encode(emitter, topics, data)), txHash: 0, logIndex: 0, token, Sync 的儲備量, TakeProfit }`；假扮 callback proxy 呼叫 `onExit`，不是 Exited → `revert(string.concat("rehearsal: take profit would be ", Rehearsal.statusName(status)))`；印出 gas 和「Once the buy is mined: bash script/trace.sh <its transaction hash>」

- [ ] **Step 1: 改 DeployScripts 測試**
  - `test_scripts_refuseTheWrongChain` 加 08
  - `test_baseSepoliaSteps_rehearseTheCopyBuyAndExit` 改名 `test_baseSepoliaSteps_rehearseTheCopyBuyExitAndTakeProfit`：07 之後再 `new Launch().run()`、設 TOKEN、06；LEADER 不改時 08 → expectRevert「pays LEADER」；把 LEADER 設成 `makeAddr("leader")` 後 08 → Exited、倉位清空、owner 拿回的 WETH 比 `DemoConfig.MAX_PER_TRADE` 多
  - `test_lasnaSteps_deployAndSetExecutor`：`reactive.WETH() == Config.BASE_SEPOLIA_WETH`、`following() == true`
- [ ] **Step 2: 實作 07、08**；Rehearsal.sol 的註解改成 06、07、08 共用
- [ ] **Step 3: 跑測試**
  Run: `forge test && forge test --match-contract DeployScriptsTest --fork-url base_sepolia && forge test --match-contract DeployScriptsTest --fork-url lasna`
  Expected: 全部通過；兩個 fork 測試各 1 passed
- [ ] **Step 4: fmt、lint、commit** `feat: add step 08, the market's pump, with a rehearsal of the take profit`

### Task 9: trace.sh

**Files:**
- Modify: `script/trace.sh`

**Interfaces:**
- Consumes: Task 3～6 的 `following()`、`trackedOf(address)`（回傳的欄位照最後的 struct，用 `forge inspect WingmanReactive abi` 確認）；executor 的 `positionOf(address)(uint256,uint256,uint256)`
- Produces: 標籤「Leader trade」改成「Trade」（`trace_one` 第一行、`--recent` 的表頭）；`--status` 多一行「Following」：`following()` 是 true → OK「leader buys are copied」，false → PROBLEM「stopped by stopFollowing(): leader buys are not copied; resumeFollowing() restarts」，讀不到 → PROBLEM；「Position in TOKEN」那一行（有倉位時）加上「take profit +X% away, stop loss −Y% away」（現價、止盈價、止損價都是 UQ112x112，用 jq 的浮點數算比例）和「leader exit pending, retried when the price is back at its estimate」（`trackedOf` 的 E 不是 0 時）

- [ ] **Step 1: 實作**
- [ ] **Step 2: 檢查**
  Run: `bash -n script/trace.sh && bash script/trace.sh --status; echo "exit $?"`
  Expected: 語法沒問題；對著現在 .env 的舊部署跑，Following 那行報「讀不到」（舊合約沒有 `following()`），其他行和以前一樣；腳本不中斷
- [ ] **Step 3: commit** `feat: show following and the exit lines in trace.sh --status`

### Task 10: CLAUDE.md

**Files:**
- Modify: `CLAUDE.md`

- [ ] **Step 1: 更新**
  - 目錄地圖：`src/libraries/PoolPrice.sol`、`test/PoolPrice.t.sol`、`script/08_*`（08 market 拉盤）
  - 常用指令：`--status` 的說明加「08 之前同 07」
  - 偵測規則：「止盈止損」那段改寫成做好的規則（Sync 比價、冷卻 20 秒各自算、一筆 Sync 最多一次、止損基準和視窗、跟賣的 E 和重試、executor 複查）
  - 交易方式：最少收到量依 kind（止盈只複查、止損複查加下限、跟賣下限以 E 為準；exitSlippageBps 100% = 一定賣）；owner 的 stopFollowing／resumeFollowing／untrack
  - 已知限制：照 spec「已知限制」的拿掉、改寫、新增
  - 重新部署時：12/5 之後的版本可以先 `stopFollowing()`，倉位用 closePosition／withdrawPosition 收掉
  - 待決定：拿掉「出場基準改用 leader 賣出那筆…」和「加一個 owner 可呼叫的取消訂閱…」（這一項定案），其餘保留
  - 進度：等 Task 11 跑通才勾
- [ ] **Step 2: commit** `docs: record the take-profit and stop-loss rules and limits in the project guide`

### Task 11: 測試網（廣播由使用者執行）

**Files:**
- Modify: `docs/superpowers/specs/2026-12-05-take-profit-stop-loss-design.md`（記錄結果）、`CLAUDE.md`（勾進度）、`.env`（使用者更新地址）

- [ ] **Step 1: 查餘額**（我跑）：follower、leader、market 的 ETH；follower 和舊 WingmanReactive 的 lREACT；舊 executor 的 ETH；follower 給舊 executor 的 WETH 授權。對照 spec「測試網」的資金
- [ ] **Step 2: 舊部署收尾**（使用者跑，指令我列出並說明作用）：撤銷舊 executor 的 WETH 授權、`withdrawEth` 領回舊 executor 的 ETH、`withdraw` 提光舊 WingmanReactive 的 lREACT。我用唯讀的 cast 確認三件事都做到
- [ ] **Step 3: 使用者把 `ETHERSCAN_API_KEY` 放進 .env**（我不讀）
- [ ] **Step 4: 部署**（Fable 的審查結果回來、該改的改完之後才開始）：每一步我先跑不廣播的模擬（`--sender`），使用者再加 `--account <帳號> --broadcast` 執行並把新地址寫進 .env：02（follower，lasna）→ 03（follower，base_sepolia，加 `--verify`；Etherscan 拒絕就改用 `--verifier blockscout --verifier-url https://base-sepolia.blockscout.com/api/`）→ 04（follower，lasna）→ 我跑 `bash script/trace.sh --status`，四個訂閱、Following、接線、手續費、WETH 都 OK
- [ ] **Step 5: 止盈那一輪**：05（market）→ 06（leader）→ `trace.sh <06>` 看到 Bought → `--status` 看到 TOKEN 在追蹤、Sync 訂閱生效 → 08（market）→ `trace.sh <08>` 看到 Exited
- [ ] **Step 6: 跟賣那一輪**：05 → 06 → `trace.sh <06>` → `--status` → 07（leader）→ `trace.sh <07>` 看到 Exited
- [ ] **Step 7: 驗證市場合約**（使用者跑 `forge verify-contract`；V2Factory 沒有建構子參數，Launchpad、V2Router 是 `(factory, weth)`）。卡住就先跳過，README 之後再補
- [ ] **Step 8: 記錄**：合約地址、三條流程每一跳的交易雜湊和時間、實收費用寫進 spec 新的「實測結果」一節；CLAUDE.md 勾掉止盈止損那一項；commit `docs: record the testnet run of take profit and the redeploy`；告訴使用者可以 /clear
