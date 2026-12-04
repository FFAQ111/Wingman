# Reactive 訂閱 Swap：設計

日期：2026-12-04　狀態：已確認

## 目的
第一版的另一半：WingmanReactive 在 Lasna 訂閱 leader 在 Base Sepolia 收到的 V2 Swap，請求回調到
WingmanExecutor 的 `onLeaderSwap`（設計見 `2026-12-04-executor-buy-design.md`）。評分的 Execution 要查得到
Reactive 交易和它觸發的回調；Integration 要 Reactive 合約做實際的事。

## 目標
- 建構子訂閱 Swap（topic2 = leader）
- `react()` 篩掉不可能是買單的形狀，組 `LeaderSwap`，請求回調
- owner 管理：`setExecutor`（只能一次）、`withdraw`（lREACT 只轉回 owner）、`coverDebt`
- 單元測試（reactive-test-lib@omni，用假 executor 記錄回調內容）

## 非目標（這一項不做）
EndToEnd（下一項：接真的 executor 和市場、兩個 eventId 測試）、部署腳本、出場和止盈止損的訂閱、PairCreated 過濾

## 反目標
- 用 revert 表示條件不符（revert 照樣收費）
- 任何把 lREACT 轉給 owner 以外地址的路徑（AbstractPayer 付給系統合約的除外）
- 舊版 API（vmOnly、rnOnly、emit Callback、ReactVM）

## 做法
- **採用**：Reactive 拆好欄位、算 eventId、篩形狀後請求回調；gasLimit 用一個常數；executor 只能設一次
- 不採用：轉送整筆 LogRecord（executor 設計時已否決）；executor 可以改（多一條把回調導到別處的路，
  而重新部署時兩個合約本來就一起換）；訂閱 PairCreated 只認真池子（待決定，第一版不做）

## 收費和 gasLimit（2026-12-04 查證）
- 照實際用量收：(用掉的 gas + extraGas) × max(tx.gasprice, basefee) × 係數 / 1000，失敗也照收
  （dev.reactive.network/economy、callback-contracts；system-smart-contracts omni 原始碼）
- 回調 gasLimit 最低 10 萬（低於會被忽略），沒有上限；`react()` 最多 90 萬 gas
- 鏈上參數：Base Sepolia proxy extraGas 80,000、maxChargeGas 50,000、係數 1100；Lasna 系統合約 100,000、50,000、1000
- 估算：一次回調約 0.0000022 ETH（Base Sepolia 0.006 gwei）；Lasna 每個事件約 0.019 lREACT（112 gwei），
  2 lREACT 約可處理 100 個事件
- `CALLBACK_GAS_LIMIT = 1_000_000`：測試量到一次跟買 22.5 萬，鏈上冷 storage 會多一些；proxy 先保留 13 萬，
  保守當成從 gasLimit 裡扣，留給 executor 的仍有實際需要的 3 倍以上；照用量收費，餘裕不花錢；官方範例也是 100 萬

## 介面（src/WingmanReactive.sol）
```solidity
contract WingmanReactive is AbstractReactive {
    uint64 public constant CALLBACK_GAS_LIMIT = 1_000_000;
    address public immutable OWNER;            // the deployer (follower)
    uint256 public immutable TRADING_CHAIN_ID; // where the leader trades and the executor lives (Base Sepolia 84532)
    address public immutable LEADER;
    address public executor;                   // set once

    event ExecutorSet(address executor);
    error NotOwner();
    error ExecutorAlreadySet();
    error ZeroAddress();

    constructor(uint256 tradingChainId, address leader) payable; // subscribes; refuses a zero leader
    function react(LogRecord calldata log) external;             // onlySystem
    function setExecutor(address executor_) external;            // onlyOwner, once, not address(0)
    function withdraw(uint256 amount) external;                  // onlyOwner, pays OWNER only
    function coverDebt() external;
}
```
訂閱：`SYSTEM.subscribe(tradingChainId, address(0), uint256(IUniswapV2Pair.Swap.selector), REACTIVE_IGNORE, uint256(uint160(leader)), REACTIVE_IGNORE)`

## react 流程
任何一步不過就 return：
1. topic0 不是 Swap（之後的項目會加別的訂閱，所以用 topic0 分派）
2. executor 還沒設
3. data 不是 128 bytes（四個 uint256）就 return：任何人都能發 topic0 相同、data 亂填的事件，直接 decode 會 revert。
   解出四個 amount；只有「amount0In > 0、amount1Out > 0、另外兩個是 0」或反過來，才可能是買單
4. 組 `LeaderSwap`：eventId = `keccak256(abi.encode(log))`、txHash = `bytes32(log.txHash)`、logIndex、
   pool = `log.contractAddress`、leader = `address(uint160(log.topic2))`、四個 amount
5. `SYSTEM.requestCallbackV_1_0({ chainId: TRADING_CHAIN_ID, recipient: executor, gasLimit: CALLBACK_GAS_LIMIT,
   payload: abi.encodeCall(IWingmanExecutor.onLeaderSwap, (address(0), swap)) })`

## 測試（test/WingmanReactive.t.sol，繼承 ReactiveTest）
- setUp：`_reactiveSetUp(Lasna)`、`_registerChain(Base Sepolia)`；在 Base Sepolia 部署發 Swap 的測試合約和記錄回調內容的
  假 executor，並註冊；切到 Lasna 部署 WingmanReactive、註冊、`setExecutor`
- 測項：收款人是 leader 才回調、付給別人不回調；payload 每個欄位都對（eventId 照 test-lib 的 `_toLogRecord` 重建整筆
  LogRecord 再算雜湊）；gasLimit 是 100 萬；不可能是買單的形狀不回調；executor 還沒設不回調；`react` 只有系統合約能呼叫；
  `setExecutor` 只有 owner、只能一次；`withdraw` 只轉回 owner
- test-lib 的陷阱見記憶 reactive-omni-libs：txHash、logIndex 是 0；沒註冊的合約發的事件會被丟掉；
  測試不能自己呼叫 `vm.recordLogs` / `vm.getRecordedLogs`

## 已知限制
- leader 直接收 WETH 的賣單也會通過形狀篩選，到 executor 才是 NotBuy，每次多一筆回調費；要省掉得等 PairCreated 那一項
- 重新部署時，舊的 Reactive 合約只要還有錢，就會繼續回調舊 executor：提領它的 lREACT（讓它停擺），並撤銷舊 executor 的 WETH 授權

## 我做的小決定
- `TRADING_CHAIN_ID`、`LEADER` 是建構子參數（immutable），不從 script/Config.sol 讀：src 不依賴 script，搬主網只要換參數
- 不另外發事件：系統合約的 `CallbackRequest` 已經帶著 payload（含 eventId、txHash），trace 查得到
- 不重複檢查 chainId、topic2：訂閱已經保證
- 建構子 payable，部署時直接注資
- owner 檢查和 executor 一樣：`onlyOwner` 修飾符包一個 private 函式（forge lint）
- 建構子的 leader、`setExecutor` 的參數拒絕 address(0)（`ZeroAddress`）：forge lint 的 missing-zero-check 會報；
  零 leader 等於誰都不跟，executor 設成零又不算設過（寫計畫時補）

## 留給實作
命名細節、NatSpec、測試輔助合約的寫法；量出一次 `react()` 的 gas，確認遠低於 90 萬
