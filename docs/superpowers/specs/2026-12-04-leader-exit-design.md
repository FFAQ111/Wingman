# leader 出場：設計

日期：2026-12-04　狀態：已確認

## 目的
跟單的另一半：leader 把我們有倉位的幣轉出（賣掉或轉到別處），executor 就把那個幣的倉位全部賣回池子，WETH 直接回 owner。
只會跟買、不會跟賣的跟單沒有用（Usefulness）；評分的 Execution 也多一條查得到的流程：leader 的 Transfer → Reactive → 出場回調。
這一項同時把跨鏈介面定成最終版，止盈止損要的欄位一次放好，下一項只加觸發邏輯。做完先上測試網跑一次當檢查點。

## 目標
- WingmanReactive 從 executor 的 PositionOpened、PositionClosed 得知持倉；持倉期間動態訂閱那個池子的 Sync，記住最新儲備量
- leader 轉出持倉的幣 → 請求出場回調，payload 帶 Reactive 記的儲備量
- executor `onExit`：最少收到量 = 用那份儲備量算出的量 ×（1 − exitSlippageBps）。達到就把整個倉位賣掉；沒達到就回狀態，倉位留著
- owner 手動平倉 `closePosition`，所得只轉回 owner
- 介面最終版：PositionOpened 帶跟買後的儲備量、止盈價、止損價；Limits 加 exitSlippageBps、止盈比例、止損比例
- demo 市場：router 加 `sell(token, minOut)`、`buy` 加 minOut，IWETH 補 withdraw
- 用 demo 實際數字的出場測試反推 exitSlippageBps 的預設值
- 腳本 07（leader 賣出，含預演）；trace.sh 支援出場；測試網重新部署，跑通買進和出場兩條流程

## 非目標（這一項不做）
- 止盈止損的觸發：Reactive 收到 Sync 時比價、冷卻時間、executor 抵達時用現價複查（下一項）
- 停止跟單用的取消訂閱（仍在待決定）
- 部分出場：leader 只賣一部分，我們照樣全部賣
- PairCreated 過濾、README、架構圖、demo 影片

## 反目標（做了就算失敗）
- 任何把錢轉到 owner 以外地址的路徑（AbstractPayer 付給 callback proxy／系統合約的除外）
- WETH 或賣出所得停在 executor
- 回調用 revert 表示條件不符（手動平倉是 owner 自己送的交易，失敗可以 revert）
- 下一項還得改事件或 struct

## 做法
- **A（採用）Reactive 追蹤池子的最新儲備量**：PositionOpened 帶跟買後的儲備量當起始值，之後由動態訂閱的 Sync 更新；
  出場回調帶這份儲備量當基準。止盈止損直接沿用同一份價格，只要加觸發條件。
- **B（不採用）只用起始值**：基準固定是跟買後的儲備量。這一項可以少寫動態訂閱，demo 的結果一樣；但跟買後價格大跌、
  leader 才出場時，基準已經過時，出場會被擋下。而且止盈止損本來就要訂閱 Sync，B 只是把工作往後挪。
- 為什麼一定要起始值：跟買交易裡的 Sync 和 PositionOpened 在同一筆交易，Reactive 收到 PositionOpened 才去訂閱 Sync，
  那筆 Sync 一定錯過（test-lib 也一樣：react() 裡的訂閱要到下一輪才生效）。demo 裡 leader 買完就賣，中間沒有別人交易，
  沒有起始值就沒有基準。

## 已決定（使用者定的）
- 採用 A
- 介面這次定成最終版：PositionOpened 帶儲備量、止盈價、止損價；Limits 加 exitSlippageBps 和止盈、止損比例。
  觸發邏輯留到下一項，事件和 struct 之後不再改
- 止損（和止盈）的最少收到量也用「Reactive 記的儲備量算出的量 ×（1 − exitSlippageBps）」，CLAUDE.md 待決定的那一題就此結掉
- 這一項包含 owner 手動平倉，所得只轉回 owner。Reactive 收到 executor 的平倉事件就取消 Sync 訂閱，手動平倉也要發這個事件
- 加一個用 demo 實際數字的出場測試（leader 賣掉全部持倉），用它反推 exitSlippageBps 的預設值
- 這一項做完先上測試網跑一次當檢查點，再做止盈止損
- 設計審查後補的：
  - `react()` 處理 Transfer 時，確認有倉位之後，再確認 data 是 32 bytes、金額大於 0，否則 return
  - 已知限制加上「leader 的轉出比 PositionOpened 先被處理就會漏接」
  - `trace.sh --status` 顯示 Reactive 是否已在追蹤 TOKEN、那個池子的 Sync 訂閱是否生效；測試網上看到之後才跑 07
  - 實作完成、上測試網之前審查一次，只看 `onExit`、`closePosition` 和共用的賣出函式
  - 「我做的決定」八點都同意
- 計畫審查後補的：
  - `--status` 逐一檢查四個固定訂閱，都 Active 才算 OK
  - 審查指示在 EndToEnd 測試完成時就交出，和 07、trace 同時進行
  - `onExit` 用 payload 儲備量算出的基準量是 0 時回 ExitSlippage、不賣
  - 執行方式 Native，第 1～7 步連續做完
- 先前就定好的（CLAUDE.md）：leader 把幣轉出 → 全部跟著出場；訂閱任何代幣的 Transfer、topic1（付款人）= leader，
  只處理有倉位的幣，持倉狀態從 executor 的事件得知；賣出時把代幣轉進池子，WETH 直接給 owner；
  router 加 `sell(token, minOut)`、`buy` 加 minOut、IWETH 補 withdraw

## 介面（最終版）

`src/interfaces/IWingmanExecutor.sol`：
```solidity
struct LeaderSwap { ... }   // 不變

/// 只往後加
enum ExitKind { LeaderExit, TakeProfit, StopLoss }

/// 賣掉一個倉位的請求
struct Exit {
    bytes32 eventId;   // keccak256(abi.encode(log))：觸發這次出場的 LogRecord（leader 的 Transfer；下一項還有 Sync）
    bytes32 txHash;    // 來源交易
    uint256 logIndex;
    address token;     // 要賣的倉位
    uint112 reserve0;  // Reactive 記的池子儲備量，照池子的順序（同 Sync）：最少收到量的基準
    uint112 reserve1;
    ExitKind kind;
}

/// 只往後加：trace 靠數字解讀
enum Status { Bought, Duplicate, NotFactoryPool, NotWethPool, NotLaunched, NotBuy, LeaderTooSmall, LeaderSold,
              Holding, MaxPositions, DailyCap, NoFunds, PriceDrift,
              Exited, NoPosition, ExitSlippage }                        // 新增這三個

event CallbackHandled(bytes32 indexed eventId, bytes32 indexed txHash, uint256 logIndex, Status status); // 不變
event PositionOpened(
    address indexed token, address indexed pool, uint256 wethIn, uint256 tokensOut,
    uint112 reserve0, uint112 reserve1,              // 跟買後的池子儲備量，照池子的順序（同 Sync）
    uint256 takeProfitPrice, uint256 stopLossPrice   // 見下面的「價格」
);
/// 任何方式賣掉倉位都發：leader 出場、止盈、止損、手動平倉
event PositionClosed(address indexed token, address indexed pool, uint256 tokensIn, uint256 wethOut);

function onLeaderSwap(address callbackSender, LeaderSwap calldata swap) external; // 不變
function onExit(address callbackSender, Exit calldata exit) external;             // onlyServiceProvider + onlyCallbackSender
```

`src/WingmanExecutor.sol`：
```solidity
struct Limits {
    uint256 maxPerTrade; uint256 dailyCap; uint256 minLeaderWeth; uint256 maxDriftBps; uint256 maxPositions; // 不變
    uint256 exitSlippageBps; // 出場最多比基準少拿這麼多
    uint256 takeProfitBps;   // 止盈價 = 均價 ×（1 + takeProfitBps）
    uint256 stopLossBps;     // 止損價 = 均價 ×（1 − stopLossBps）
}
struct Position {
    uint256 tokens;          // 持有量；0 表示沒有倉位
    uint256 takeProfitPrice; // 同 PositionOpened，下一項的現價複查要讀
    uint256 stopLossPrice;
}
mapping(address token => Position) public positionOf;               // 取代原本的 uint256 版本
function closePosition(address token, uint256 minWethOut) external;  // onlyOwner
```

**價格**：一單位代幣（最小單位）值多少 WETH（wei），× 2^112，也就是 Uniswap V2 價格預言機用的 UQ112x112。
- 均價 = wethIn × 2^112 ÷ tokensOut（我們實際付的）
- 止盈價 = 均價 × (10,000 + takeProfitBps) ÷ 10,000；止損價 = 均價 × (10,000 − stopLossBps) ÷ 10,000
- 池子現價 = WETH 儲備量 × 2^112 ÷ 代幣儲備量；下一項拿它和止盈價、止損價比
- 用 2^112 而不是 1e18：迷因幣單價可以小到 1e-18 WETH，1e18 的精度不夠

## executor

**`onExit`**，依序檢查，任何一步不過就 return 對應的狀態：
1. eventId 處理過 → Duplicate；沒處理過就標記
2. 這個代幣沒有倉位 → NoPosition
3. pool = `FACTORY.getPair(token, WETH)`；WETH 在哪一邊：`address(WETH) < token` 就是 token0
4. 用池子現在的儲備量算整個倉位能換多少 WETH（out）；用 payload 的儲備量算基準量（bench）。bench 是 0（payload 的儲備量是 0，
   minOut 會變成 0，等於沒有保護）→ ExitSlippage；否則 minOut = bench × (10,000 − exitSlippageBps) ÷ 10,000。
   out 是 0 或低於 minOut → ExitSlippage，倉位不動
5. 刪倉位、倉位數減一、發 PositionClosed，再把代幣轉進池子、`swap(…, OWNER, "")` → Exited

這一項 executor 不看 kind：Reactive 只會送 LeaderExit。止盈止損的現價複查下一項才加。

**`closePosition(token, minWethOut)`**（onlyOwner）：沒有倉位、out 是 0 或低於 minWethOut 就 revert；其餘同第 3～5 步。
第 3～5 步寫成一個共用的賣出函式，WETH 一律給 owner，一律發 PositionClosed。

**跟買的改動**：
- swap 之後讀 `getReserves()`，放進 PositionOpened。用 swap 前的儲備量自己加減，遇到池子有還沒 sync 的餘額時會算錯
- 照「價格」那一節算出止盈價、止損價，連同持有量存進 Position
- 換算成交量的 V2 公式抽成共用的 private 函式，買進、出場、手動平倉都用它

**setLimits**：除了原本的檢查，再拒絕沒有意義的值：exitSlippageBps、stopLossBps 超過 10,000；takeProfitBps 是 0，
或大到算價格會溢位（跟買回調會因此 revert）。

## WingmanReactive

訂閱（新增）：
- 建構子：`subscribe(TRADING_CHAIN_ID, address(0), Transfer.selector, leader, REACTIVE_IGNORE, REACTIVE_IGNORE)`
- `setExecutor`：訂閱 executor 的 PositionOpened、PositionClosed（`subscribe(TRADING_CHAIN_ID, executor, <selector>, IGNORE, IGNORE, IGNORE)`）
- 收到 PositionOpened：`subscribe(TRADING_CHAIN_ID, pool, Sync.selector, IGNORE, IGNORE, IGNORE)`；
  收到 PositionClosed：用完全相同的參數 unsubscribe

狀態：`poolOf[token]`（持倉期間不是 0）、`reservesOf[pool]`（最新的 reserve0、reserve1）

`react()` 依 topic0 分派：
| 事件 | 處理 |
|---|---|
| Swap | 不變（跟買） |
| Transfer（leader 轉出） | `poolOf[log.contractAddress]` 是 0 就 return；data 不是 32 bytes 或金額是 0 就 return；否則請求 `onExit`，帶 `reservesOf[pool]`、kind = LeaderExit |
| Sync | 池子不在追蹤中就 return（取消訂閱生效前還可能收到）；否則記下儲備量 |
| PositionOpened | 記 poolOf、用事件裡的儲備量當起始值、訂閱 Sync |
| PositionClosed | 刪 poolOf、reservesOf，取消 Sync 訂閱 |

**為什麼要擋 0 元轉帳**：大多數 ERC20（OpenZeppelin、demo 的 ERC20 都是）的 `transferFrom(leader, 任意地址, 0)`
不需要 leader 授權就會成功，並發出付款人是 leader 的 Transfer（地址投毒就是用這招）。不擋的話，任何人花一點 gas
就能逼我們全部賣掉，每次白虧一趟來回（demo 數字約 5.4%）。金額大於 0 的 Transfer 要 leader 本人轉、或 leader 授權過的人轉，
外人做不出來。ERC721 的 Transfer topic0 相同但沒有 data，長度檢查一併擋掉。

**順序假設**：V2 的賣單是先把代幣轉進池子、再 swap（我們的 router 和 Uniswap 的 router 都是），所以 leader 的 Transfer
排在同一筆交易的 Sync 之前；Reactive 處理 Transfer 時，手上是賣出前的價格。萬一網路先送 Sync，基準就變成 leader 賣出後的
價格：出場照樣成交，只是保護更緊。

## demo 市場
- `buy(token, minOut)`：成交量低於 minOut 就 revert
- `sell(token, minOut)`：賣掉呼叫者的全部餘額，要先 approve router。`transferFrom(呼叫者 → 池子)`，這筆 Transfer
  （topic1 = leader）就是 WingmanReactive 要抓的；池子把 WETH 付給 router 而不是賣方，所以 Swap 的收款人不是 leader，
  不會多觸發一次沒用的 onLeaderSwap；router 再 withdraw 成 ETH 轉給呼叫者。低於 minOut 就 revert
- router 的 `receive()` 只收 WETH 合約轉來的 ETH
- IWETH 補 `withdraw(uint256)`；測試用的 WETH 照 WETH9 實作（燒掉、發 Withdrawal、用 `transfer` 送 ETH，只給 2300 gas，
  router 的 receive() 太耗 gas 時測試抓得到）

## 腳本和 trace
- DemoConfig：新增 EXIT_SLIPPAGE_BPS（反推，見下）、TAKE_PROFIT_BPS = 5000、STOP_LOSS_BPS = 3000（暫定，下一項依 demo 調整）；
  DemoConfig 和 05 裡「倉位不會關閉」之類過時的註解一併更新
- 03：Limits 帶新欄位
- 06：`router.buy(token, 0)`；狀態名稱補上新的三個（和 07 共用一份）
- 新增 `07_LeaderSell.s.sol`（leader，Base Sepolia）：先讀池子儲備量（Reactive 這時手上的基準），廣播 approve + `sell(token, 0)`；
  停止廣播後假扮 callback proxy 呼叫 `onExit(REACTIVE, Exit{…, LeaderExit})`，不是 Exited 就 revert、什麼都不廣播；印出回調 gas
- demo 腳本的 minOut 一律傳 0：測試網上的 demo 帳號不需要防夾，minOut 的行為由測試涵蓋
- DeployScripts 測試：07 加進「拒絕錯的鏈」；Base Sepolia fork 測試在 06 之後接著跑 07，確認 Exited、倉位清掉、owner 收到 WETH
- `trace.sh --status` 的訂閱檢查改成逐一列出四個固定訂閱（leader 的 Swap、leader 的 Transfer、executor 的 PositionOpened、
  PositionClosed），每個都要找得到、而且是 Active。原本只看「現有的訂閱是否都 Active」，少了一個也看不出來：PositionOpened 的訂閱
  沒生效時，買進照常、出場卻永遠不會發生
- `trace.sh --status` 多一行「TOKEN 的倉位」：executor 的 `positionOf(TOKEN)`、WingmanReactive 的 `poolOf(TOKEN)`
  （Lasna），以及 `rnk_getFilters` 裡有沒有「ChainId 84532、Contract = 那個池子、Topics[0] = Sync」的訂閱且 WingmanReactive
  的 config 是 Active（每筆 filter 的格式：`{Uid, ChainId, Contract, Topics[4], Configs[{Contract, RvmId, Active}]}`，
  2026-12-04 查證）。TOKEN 沒設就略過這一行；沒有倉位時照實顯示，不算 PROBLEM（還沒跟買或已經出場都是正常狀態）
- trace.sh：STATUS_NAMES 補三個；「Leader buy」的標籤改成不分買賣的說法；「這筆交易沒有 Swap」的提示不能在出場時誤報
  （leader 轉到別的錢包就沒有 Swap）。查找方式不用改：Exit 的前三欄和 LeaderSwap 一樣是 eventId、txHash、logIndex，
  來源 txHash 在 CallbackRequest 裡的位置不變；CallbackHandled 也沒變
- 手動平倉不另寫腳本：README 寫 `cast send` 指令（owner 自己執行）

## Demo 數字：exitSlippageBps 的預設值
照 V2 公式（含 0.3% 手續費）用 DemoConfig 的數字估算，基準 = leader 賣出前 Reactive 記的儲備量：

| 情境 | 照基準可換 | 實際換到 | 少拿 |
|---|---|---|---|
| leader 買一次（demo），跟買後全部賣掉 | 0.0000198825 | 0.0000189196 | 484 bps |
| leader 跟買後又買三次（共 4 倍，我們因 Holding 不跟），再一次全部倒掉 | 0.0000228031 | 0.0000189272 | 1700 bps |

- 規則（我的提議）：預設值要讓 4 倍的情境照樣出場，無條件進位到 1000 bps 的倍數 → 預計 2000。「預設要寬」：迷因幣池子淺，
  leader 自己砸出的價差不在基準裡；4 倍和跟買價差測試的反向情境用的倍數一樣
- 測試反推：demo 情境記錄實際少拿多少 bps；4 倍情境在預設值下要是 Exited；限額略低於 demo 情境的值 → ExitSlippage
- 實測（WingmanExecutor.t.sol 的兩個 demoNumbers 出場測試）：demo 情境 484 bps、4 倍情境 1699 bps → 預設值 2000 不變；
  demo 的出場回調用掉 133,527 gas
- 順帶一提：兩個情境我們這一趟都虧約 5.4%（淺池子來回的手續費和價差），demo 影片裡看得到

## 測試
- WingmanExecutor.t.sol：
  - onExit 照池子價格賣掉整個倉位、WETH 給 owner、倉位和倉位數更新、發 PositionClosed、狀態 Exited；WETH 在 token0、token1 兩種排法都對
  - NoPosition（沒有倉位、已經賣掉）、Duplicate、ExitSlippage（倉位不動）、只有 proxy 和 WingmanReactive 能呼叫
  - closePosition：只有 owner、所得只給 owner、沒有倉位或低於 minWethOut 就 revert
  - PositionOpened 的儲備量等於跟買後池子的 getReserves；止盈價、止損價照均價算；Position 存對
  - 出場後同一個幣可以再跟買（不再是 Holding）
  - setLimits 拒絕新欄位的無效值
  - demo 數字的出場測試（上一節）
- WingmanReactive.t.sol（RecordingExecutor 加 onExit 記錄，並能從 executor 的地址發 PositionOpened、PositionClosed）：
  - 建構子訂閱 Transfer；setExecutor 訂閱 executor 的兩個事件
  - PositionOpened → 訂閱 Sync、記起始值；Sync → 更新；leader 轉出持倉的幣 → onExit 帶的是最新儲備量；轉出沒持倉的幣 → 不回調
  - 持倉的幣上，金額 0 的 Transfer、data 長度不對的 Transfer（例如 ERC721 形狀）→ 不回調
  - PositionClosed → 用相同參數取消訂閱；之後 leader 再轉出 → 不回調；取消後才到的 Sync → 忽略
  - 每條路徑的 react() gas 遠低於 90 萬
- EndToEnd.t.sol：
  - leader 買 → 跟買 → leader 全部賣掉 → 跟著出場，WETH 回到 follower，Sync 訂閱取消
  - 跟買後別人交易一次 → 出場用的基準是那筆的 Sync
  - 手動平倉 → Reactive 停止追蹤，leader 之後再轉出不會回調
  - 第三方對持倉的幣做 `transferFrom(leader, 自己, 0)`（真的 MemeToken：demo 的 ERC20 允許，`allowance -= 0` 不會出錯）
    → 不請求回調，倉位還在
  - 新發的幣要 `_registerContract`，不然它的 Transfer 會被 test-lib 丟掉
- DemoMarket.t.sol：buy 低於 minOut revert；sell 賣光餘額、ETH 給賣方、低於 minOut revert、Swap 的收款人是 router、
  賣方的 Transfer topic1 是賣方；WETH 的 withdraw
- UniswapV2Layout.t.sol：多鎖 Transfer 的 topic0（0xddf252ad…）和付款人在 topic1，搬主網時訂閱才對得上
- DeployScripts.t.sol：見上一節

## 測試網檢查點
1. 舊的收尾（CLAUDE.md「重新部署時」）：提光舊 WingmanReactive 的 lREACT、`withdrawEth` 領回舊 executor 的 ETH、撤銷舊 executor 的 WETH 授權
2. 01 → 02 → 03 → 04 → `trace.sh --status` → 05 → 06 → `trace.sh <06 的交易>` → `trace.sh --status` 顯示 TOKEN 有倉位、
   Reactive 在追蹤、Sync 訂閱 Active → 07 → `trace.sh <07 的交易>`
   （router 改了所以 01 要重跑；factory 和 launchpad 跟著重新部署最簡單）
3. 兩條流程的交易雜湊、合約地址、實收費用記進這份文件

上測試網之前先審查一次（Fable 視窗，主視窗寫好要貼過去的指示）：只看 `onExit`、`closePosition` 和共用的賣出函式，
這一項新增的兩條把錢送出去的路徑。這幾個函式在 EndToEnd 測試完成時就定案，所以審查指示在那時交出，和腳本、trace 的工作同時進行；
Fable 跑測試時用自己的 `--out`、`--cache-path`，不和主視窗搶同一個編譯資料夾。
- 資金夠：market 約 0.028 ETH（01 約 0.00006 + 一個池子 0.001）；follower 約 0.034 ETH，lREACT 約 0.94 + 舊合約領回約 0.98；
  leader 約 0.0099 ETH。Reactive 這一版每個 Sync、每筆 leader 轉出、每個 executor 事件都要付一次 react()（約 0.013 lREACT）

## 已知限制（寫進 CLAUDE.md，之後進 README）
- leader 任何一筆轉出（再小也算）都會讓我們全部出場；leader 只賣一部分，我們也全賣
- Reactive 要收到 PositionOpened 才知道有這個倉位；那時它若欠費停擺，這個倉位就不會自動出場，只能手動平倉
- leader 的轉出如果比我們的 PositionOpened 先被 Reactive 處理，那筆轉出會因為「沒有倉位」被忽略，倉位留著。
  例如 leader 在同一個區塊、我們的跟買之前先賣掉一部分（餘額仍夠，跟買照樣成交）；網路若不照區塊順序處理事件也會發生
  （官方文件沒查到順序保證）
- leader 自己砸出的價差超過 exitSlippageBps 時，出場會被擋（ExitSlippage）。回調不會重試，倉位要等 leader 下一次轉出、
  止盈止損（下一項）或手動平倉
- 持倉期間池子的每筆交易（Sync）、leader 的每筆轉出（任何代幣）都觸發一次 react()，都要付 lREACT

## 實測結果（2026-12-04 測試網檢查點）

**跟買：leader 買進 → Reactive → 回調**

| 跳 | 鏈、區塊 | 時間 | 交易 |
|---|---|---|---|
| leader 用 0.000025 ETH 買 WDEMO | Base Sepolia 67413090 | 17:14:46 UTC | [0xf04e053be1524b72a8863739ad8a91c5a84897687ba12b79f768115df0abd986](https://sepolia.basescan.org/tx/0xf04e053be1524b72a8863739ad8a91c5a84897687ba12b79f768115df0abd986) |
| WingmanReactive 的 react()，請求 onLeaderSwap | Lasna 9949103 | 同一秒（兩條鏈的時間戳差 1 秒） | [0x8803322fc5434b0bd4cb84593466456cd9ff7c459d3a4920978f226a554cb1b2](https://lasna.reactscan.net/tx/0x8803322fc5434b0bd4cb84593466456cd9ff7c459d3a4920978f226a554cb1b2) |
| 回調：跟買 0.00002 WETH，Bought | Base Sepolia 67413096 | +2 秒 | [0x2d0480d00b2146b24187320221e4e6b4902d2a44b7889581fd965b17d7991cbb](https://sepolia.basescan.org/tx/0x2d0480d00b2146b24187320221e4e6b4902d2a44b7889581fd965b17d7991cbb) |

**出場：leader 賣出 → Reactive → 回調**

| 跳 | 鏈、區塊 | 時間 | 交易 |
|---|---|---|---|
| leader 賣掉全部 WDEMO（前一筆是 approve：0xed5e35ac79b1c7fad2cd5a0e879bee033cdcf748d0bc1799c6cff977c2112b57） | Base Sepolia 67415055 | 17:21:19 UTC | [0x30bd1d73d228a94b239662c94e4354282da2ae3c62b1a76e40acf92130afbcf5](https://sepolia.basescan.org/tx/0x30bd1d73d228a94b239662c94e4354282da2ae3c62b1a76e40acf92130afbcf5) |
| WingmanReactive 的 react()，請求 onExit | Lasna 9949465 | +0 秒 | [0x6519fade8ddef753aaff1f1c31908db867c44f60d7fe028bf40fd5932198da7a](https://lasna.reactscan.net/tx/0x6519fade8ddef753aaff1f1c31908db867c44f60d7fe028bf40fd5932198da7a) |
| 回調：賣出整個倉位，Exited | Base Sepolia 67415061 | +2 秒 | [0x93fd59fb7644dc0a79c20ab11956c2e24dd89c77c32ab6ea8fb7c2ac25b64c68](https://sepolia.basescan.org/tx/0x93fd59fb7644dc0a79c20ab11956c2e24dd89c77c32ab6ea8fb7c2ac25b64c68) |

出場後：executor 的倉位清空；WingmanReactive 的 `poolOf(WDEMO)`、`reservesOf(pool)` 歸零；`rnk_getFilters` 裡那個池子的
Sync 訂閱已沒有 WingmanReactive 的 config（取消訂閱生效）。follower 的 WETH：0.00038 → 跟買後 0.00036 → 出場後
0.000378919611250232，這一趟拿回 0.0000189196，虧 5.4%（和 spec 的估算一致）。

**合約**

| 合約 | 鏈 | 地址 | 部署交易 |
|---|---|---|---|
| V2Factory | Base Sepolia | 0x09d3791041D69C88Ad827A493181a1Dc90bc2954 | 0x0f6f03df47a74c5e04a5831e60eac8980c3148db29a340f228d27b72924c9bd5 |
| Launchpad | Base Sepolia | 0x728deEddA83cb6929cdF96908e9cBc8DbdeF8740 | 0x1aed1036a6e8287598b452871f47ccc4e0b48e4bcafee67aca63dcfcc80c3d95 |
| V2Router | Base Sepolia | 0xA422bB945F19E74d0dAE964F415d587ccF2a256F | 0x12b8790d82297e15ab622c59726455a140ceb0a440f7e825399954dab85d232c |
| WingmanReactive | Lasna | 0x3B1D1Ee7beeBdAAD3f9A9d5c5Ae0f9d63a5bd7af | 0x9f62bd10e5143a1bb4700676d1875008cce532c35d347678a97354bc047e79c7 |
| WingmanExecutor | Base Sepolia | 0xda39b9d094802Cf2B5Bd46784f9C564877e46c17 | 0x3b8f133117cfcb7d0eb8bf7eb8e87c939d9217df70fc7926b2dfd62f7177e715 |
| setExecutor | Lasna | — | 0xd0c3fc09125acd8288d607af3373e7216f860b4a27efb513c1bef9498909ac35 |
| WDEMO、池子 | Base Sepolia | 0xEe794E33Bf948d6053eF456FFd515d5469Df2a1d、0x2b5801806C607943e348Aad143D6ab8dC03a0F75 | 0x7113fa2447fcaaa9138155eb15cd2b4a50fb79d4bc87361e24adb7b9792691f9 |

03 另外三筆：注資 0x260bd32091a019becae47941938ab41651887d9d0a026d284cefc19323df95d2、包 WETH
0x0fef67ff884a5e2f01fff52f956bcd195058c19fce8655dd4679ffe4124d5860、授權 0x4c8434ed2ccf19c6bc385cdf3e1e0416ffc10cf9740860cca0bb796c5e56f52a。
舊部署（12/4 第一次）已收尾：WETH 授權歸零、executor 的 ETH 和 WingmanReactive 的 lREACT 都領回。

**實收費用**（合約在那一塊前後的餘額差）

| | 實收 |
|---|---|
| 跟買回調（executor，區塊 67413096） | 0.0000023266848 ETH |
| 出場回調（executor，區塊 67415061） | 0.0000012416976 ETH |
| 請求跟買的 react()（Lasna 9949103） | 0.0128746 lREACT |
| PositionOpened 的 react()（含訂閱 Sync） | 0.0161063 lREACT |
| 請求出場那一塊（leader 的 Transfer 和賣出那筆 Sync，同一塊） | 0.0248233 lREACT |
| 之後（PositionClosed 等） | 0.0126235 lREACT |
| 一整輪合計 | 0.0664277 lREACT：1 lREACT 約夠 15 輪 |

預演量到的回調 gas（鏈上真實狀態）：跟買 296,037、出場 131,182。

## 實作後的審查（Fable，2026-12-04）
八個 commit 沒有會擋住測試網實跑的錯誤。四個設計上的漏洞，決定如下（細節寫進 CLAUDE.md 的已知限制）：
1. 出場在容許滑價內會被夾（leader 的 Transfer 公開、回調要幾秒）→ 寫進已知限制；之後可改用 leader 賣出後那筆 Sync
   當基準、配較緊的滑價（待決定）
2. 出場基準可能是舊的（Sync 訂閱生效前、欠費期間的 Sync 收不到）→ 寫進已知限制；`trace.sh --status` 比對
   WingmanReactive 記的基準和池子現在的儲備量，不一致就報 PROBLEM（07 的預演用的是後者）。不改 07：它跑在 Base 的
   fork 上讀不到 Lasna，改成跨鏈腳本後 fork 測試的替身地址也會失效
3. 換不到 WETH 的倉位關不掉 → 止盈止損那一項加 owner 放棄倉位的函式；在那之前寫進已知限制
4. WingmanReactive 漏掉 PositionClosed 時追蹤清不掉 → 止盈止損那一項加 owner 清除追蹤的函式；在那之前寫進已知限制
另補一條限制：任何人都能呼叫被追蹤池子的 sync()，讓 WingmanReactive 多付 react() 的費用。
小問題：trace 一筆交易只顯示第一個回調（寫進說明，手上沒有一筆觸發兩個回調的鏈上資料可驗證）；trace.sh 的註解、
CLAUDE.md 的 IWETH 說明已改；CLAUDE.md 的進度等測試網跑通才勾。

## 交件前的審查（2026-12-05）
針對完成報告的第 5、7 項（基準過時要手動平倉、owner 函式延到止盈止損）提了兩個建議，決定如下：
1. owner 的逃生口。`closePosition(token, minWethOut)` 在這一項已經做好，測試網的 executor 也有（bytecode 裡查得到
   selector）。審查以為它延到了止盈止損，是完成報告第 7 項寫得不清楚：延後的是「放棄換不到 WETH 的倉位」和
   「WingmanReactive 清除追蹤」。照建議加 `withdrawPosition(token)`：不賣，把整個倉位的代幣轉給 owner，一樣發
   PositionClosed（wethOut 為 0），WingmanReactive 照常停止追蹤。它取代原本計畫的「放棄倉位」（代幣不必留在 executor），
   解掉 Fable 審查第 3 項。所有平倉都經過 `_close`（刪倉位、減持倉數、發 PositionClosed），以後的出場方式不會漏發
2. 建議自動出場改用回調當下的池子儲備量算最少收到量：不採用。executor 在同一筆交易裡用同一組儲備量算出 wethOut 並成交，
   wethOut 乘 (1 − exitSlippageBps) 當下限一定滿足，等於沒有保護。看到 leader 的 Transfer 的人可以在回調到達前先砸盤、
   讓我們照樣賣出、再買回，砸多深都行。Base 沒有公開的交易池也擋不了：攻擊者看的是已經上鏈的 Transfer，回調約 2 秒後才到，
   他不必看到我們的交易。審查擔心「最需要出場時出不去」，實際的成因是 leader 自己砸出的價差，加上這 2 秒內別人的交易，
   超過 exitSlippageBps；並不是基準過時，因為持倉期間 WingmanReactive 收得到每一筆 Sync，基準就是 leader 賣出前一刻的
   儲備量。被擋時倉位還在，owner 可以用 closePosition 自訂下限賣掉。根本的解法是待決定的「改用 leader 賣出那筆交易裡的
   Sync 當基準」：leader 的砸盤不再算進容許範圍，基準也沒人操縱得了（同一筆交易裡插不進別人的交易）

## 給 README 和影片（之後那一項用）
- README 寫明 exitSlippageBps 預設 20% 是配合測試網淺池子的值（比照 maxDriftBps）
- 影片主動講一句：跟著 leader 進出一趟約虧 5.4%，是淺池子的手續費和價差造成的。止盈做完後，影片主打「價格上漲後自動止盈」

## 我做的決定
- 出場只有一個回調 `onExit`，用 kind 區分 LeaderExit、TakeProfit、StopLoss，不是每種觸發各一個函式：介面這次就定下來，
  下一項只要送新的 kind。這一項 executor 不看 kind
- PositionOpened 和 Exit 的儲備量照池子的順序（同 Sync）：Reactive 原樣轉交，不必知道哪邊是 WETH。
  下一項比價時才需要知道，到時候 WingmanReactive 加 WETH 地址當建構子參數（不是事件或 struct，不違反「不再改」）
- 價格用 UQ112x112；止盈、止損相對於我們的均價（wethIn ÷ tokensOut）
- Position 現在就存止盈價、止損價，下一項的複查直接讀，不必改 struct
- PositionClosed 不帶原因：回調有 CallbackHandled 的狀態，手動平倉就是 closePosition 那筆交易
- 新狀態 Exited、NoPosition、ExitSlippage；止盈止損的狀態下一項再往後加（Status 規則本來就允許）
- `sell` 賣掉全部餘額（照進度表寫的簽名，只有 token 和 minOut）；池子付給 router，不讓 leader 的賣單多觸發一次 onLeaderSwap
- demo 腳本的 minOut 傳 0
- exitSlippageBps 預設值的規則（4 倍情境）；TAKE_PROFIT_BPS、STOP_LOSS_BPS 先暫定 5000、3000
- PositionOpened 改在 swap 之後發，帶實際的儲備量
- react() 不重複檢查發事件的合約和 leader：訂閱已經保證（和 Swap 的處理一致）
- Transfer 用一個固定訂閱（CLAUDE.md 偵測規則），不隨持倉動態訂閱
- 手動平倉不寫腳本

## 寫計畫時多做的決定
- 共用的賣出函式拆成 `_quoteSale`（view：池子、WETH 在哪邊、照現價能換多少）和 `_sell`（刪倉位、發 PositionClosed、轉幣、
  swap 給 OWNER）；`onExit` 和 `closePosition` 只差在最少收到量從哪來、不達標時 return 還是 revert
- `MAX_TAKE_PROFIT_BPS = 1_000_000`（止盈價最多是均價的 101 倍），在這個上限內算價格不會溢位
- 錯誤名稱：`ExitSlippageTooHigh`、`StopLossTooHigh`、`TakeProfitOutOfRange`、`NothingToClose`、`BelowMinWethOut`；
  router 的 `BelowMinOut`、`NotWeth`、`EthTransferFailed`
- WingmanReactive 用「`reservesOf[pool]` 不是 0」判斷池子是否在追蹤中（V2 池子有過流動性後儲備量不會歸零）
- 06、07 共用 `script/Rehearsal.sol`（狀態名稱、從 log 讀 CallbackHandled 的狀態）
- 07 給 router 無上限授權（router 只從呼叫者身上拉幣），被錯的帳號執行時會報「付款人不是 LEADER」
- trace.sh 的提示改成「這筆交易既沒有 Swap 也沒有 Transfer」才印

## 留給實作
命名細節、NatSpec、測試輔助合約（在 Base Sepolia 發 Transfer、PositionOpened、PositionClosed 的替身）；
setLimits 的確切上限；量出 onExit 回調和每條 react() 路徑的 gas；06 和 07 共用狀態名稱的方式；CLAUDE.md 的更新
（待決定那題、偵測規則和交易方式、已知限制、目錄地圖、「倉位不會關閉」的說明、進度）
