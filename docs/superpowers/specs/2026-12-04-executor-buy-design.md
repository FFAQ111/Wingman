# executor 買進：設計

日期：2026-12-04　狀態：已確認

## 目的
Wingman 的第一條回調路徑：leader 在 V2 池子買進迷因幣，WingmanReactive（下一項）送來回調，
executor 在 Base Sepolia 重新檢查一次，通過就用 owner 的 WETH 直接對池子跟買。
12/4 的第一版只有這條路徑；評分的 Execution 要求鏈上查得到「來源事件 → Reactive → 回調」。

## 目標
- 回調 `onLeaderSwap`：照 CLAUDE.md 的六項檢查，通過就買，不通過就 return；每次都發 `CallbackHandled` 記錄結果
- 跟買金額 = min(leader 付的 WETH, 單筆上限)
- 單元測試涵蓋成交和每一種被擋下的情況，外加一個用 demo 實際數字的買進測試

## 非目標（這一項不做）
WingmanReactive、EndToEnd 測試、部署腳本、出場（leader 轉出、止盈止損、手動平倉）、PairCreated 過濾、多個發射平台

## 反目標（做了就算失敗）
- 任何把錢轉到 owner 以外地址的路徑（AbstractPayer 付給 callback proxy 的除外）
- WETH 停留在 executor
- 用 revert 表示「條件不符」

## 做法
- **A（採用）Reactive 拆好欄位再傳**：`onLeaderSwap(callbackSender, LeaderSwap)`。看 executor 的函式簽名就知道它用到哪些資料；
  payload 大約只有 B 的一半；Reactive 也做了實際的事（評分的 Integration）。
- **B（不採用）Reactive 轉送整筆 LogRecord**：executor 自己算 eventId、自己拆欄位。去重編號和檢查在同一個合約，
  但 executor 要依賴 LogRecord 的格式，payload 大約多一倍，Reactive 合約幾乎只剩轉送。

## 已決定（使用者定的）
- 工廠檢查：`factory.getPair(pool.token0(), pool.token1()) == pool`，排在所有轉帳之前
- token0、token1 用限制 gas 的呼叫讀，失敗回 NotFactoryPool，假合約燒不光整個 gasLimit
- eventId 一進來就標記，在任何外部呼叫之前；被擋下的事件也算處理過，重送不會再跑一次
- 授權額度和 owner 的 WETH 餘額先檢查，不足就 return
- `CallbackHandled` 帶來源 txHash、logIndex 和狀態（成交，或被哪一條檢查擋下）；Status 之後只往後加
- 剩下的 ETH 只能提領回 owner
- 用 demo 實際數字（池子深度、leader 金額、跟買金額）的買進測試必須是 Bought 而不是 PriceDrift；
  maxDriftBps 的預設值和 demo 金額由這個測試反推
- PositionOpened 到止盈止損那一項會加欄位、要重新部署；提交用的合約地址和交易雜湊以最終版為準

## 介面（src/interfaces/IWingmanExecutor.sol）
```solidity
struct LeaderSwap {
    bytes32 eventId;   // keccak256(abi.encode(log))
    bytes32 txHash;    // 來源交易（LogRecord.txHash）
    uint256 logIndex;
    address pool;      // 發出 Swap 的合約；executor 驗過才算數
    address leader;    // topic2
    uint256 amount0In;
    uint256 amount1In;
    uint256 amount0Out;
    uint256 amount1Out;
}
/// 只往後加：trace 靠數字解讀
enum Status {
    Bought, Duplicate, NotFactoryPool, NotWethPool, NotLaunched, NotBuy, LeaderTooSmall,
    LeaderSold, Holding, MaxPositions, DailyCap, NoFunds, PriceDrift
}
event CallbackHandled(bytes32 indexed eventId, bytes32 indexed txHash, uint256 logIndex, Status status);
event PositionOpened(address indexed token, address indexed pool, uint256 wethIn, uint256 tokensOut);
function onLeaderSwap(address callbackSender, LeaderSwap calldata swap) external; // onlyServiceProvider + onlyCallbackSender
```

## 回調流程
依序檢查，任何一步不過就 return 對應的狀態：
1. eventId 處理過 → Duplicate；沒處理過就標記
2. 用限制 gas 的 staticcall 讀 pool 的 token0、token1（失敗當成 address(0)）；`factory.getPair(token0, token1) != pool` → NotFactoryPool
3. 兩邊都不是 WETH → NotWethPool；另一邊就是要買的代幣
4. 白名單發射平台沒發過這個代幣 → NotLaunched
5. 不是單純的「WETH 進、代幣出」→ NotBuy；leader 付的 WETH 低於門檻 → LeaderTooSmall
6. leader 現在的代幣餘額 < 這筆買到的量 → LeaderSold
7. 已經有這個代幣的倉位 → Holding；倉位數已滿 → MaxPositions
8. 金額 = min(leader 付的 WETH, 單筆上限)；今天（UTC）已花的加上這筆超過每日上限 → DailyCap
9. owner 給 executor 的 WETH 授權額度或 owner 的 WETH 餘額不足 → NoFunds
10. 用池子儲備量和手續費算出能買到的量。最少要買到：金額 × leader 買到的代幣 ÷ leader 付的 WETH ÷ (1 + maxDriftBps)；
    低於這個量或等於 0 → PriceDrift
11. 先記帳（今天已花、倉位、倉位數），再 `transferFrom(owner → pool)`、`pool.swap(..., executor, "")`，
    發 PositionOpened → Bought

## Demo 數字
leader 買完、價格已被推高之後才輪到我們，所以我們的均價天生比 leader 貴。忽略手續費時：
偏離 ≈ (leader 金額 + 跟買金額) ÷ 池子的 WETH 深度。
照目前資金（market 0.005、leader 0.002、follower 0.002 ETH），leader 和跟買各占池子 2～3%：

| 數字 | 值 | 理由 |
|---|---|---|
| 池子 WETH 深度 | 0.002 ETH | market 開兩個池子還留得下 gas |
| leader 每筆 | 0.00005 ETH | 池子的 2.5% |
| 單筆上限 | 0.00004 ETH | 池子的 2%；跟買 = min(0.00005, 0.00004)；偏離約 4.5%（449 bps） |
| 門檻 | 0.00003 ETH | leader 每筆都超過 |
| 每日上限 | 0.0004 ETH | 十筆 |
| 最多持倉數 | 3 | |
| maxDriftBps | 1000 | 測試反推：偏離 449 bps 再留 500 bps 給一筆小額交易插隊。leader 買到池子的 10% 時偏離約 12%，會被擋成 PriceDrift（反向測試） |

這些數字放在 `script/DemoConfig.sol`，測試和之後的部署腳本共用，改了數字測試會重新驗證。

## 已知限制（寫進 CLAUDE.md，之後進 README）
- 假事件可以拿來燒回調費：讀假池子的 gas 有上限，但每個假事件仍要付一次回調費，累積起來足以耗盡預付費用、讓服務停擺
- 白名單發射平台誰都能發幣：有人可以發自己的幣、替 leader 買一點（剛好超過門檻），讓我們跟買、占滿持倉名額，
  之後真正的跟單都會被 MaxPositions 擋下

## 我做的小決定
- 讀 token0、token1 用限制 gas（20,000）的 staticcall，不用 try/catch：try/catch 接不住「回傳資料格式錯」
  （例如回傳 0 bytes 或位址的高位不是 0），那種情況會直接 revert。staticcall 加長度和位址範圍檢查，任何失敗都當成
  address(0)，工廠檢查自然不過 → NotFactoryPool。20,000 gas 遠多於真的 V2 池子所需（讀一個 storage 約 2,500），
  也順帶限制了假合約回傳超大資料能燒的 gas
- 每日上限用 UTC 日曆日（`block.timestamp / 1 days`）；滾動 24 小時要多記很多狀態
- 額度不夠就整筆跳過，不買零頭
- 同一個代幣已經有倉位就不加碼（Holding）：一個代幣一個倉位，之後出場和止盈止損比較好算
- 「leader 還持有」是指 leader 現在的餘額 ≥ 這筆買到的量；如果只看 > 0，別人轉 1 wei 給 leader 就能通過
- 限額（單筆上限、每日上限、門檻、maxDriftBps、最多持倉數）放在一個 `Limits` struct，owner 可以用 `setLimits` 改，
  不用重新部署。要停止跟單就撤銷 WETH 授權，之後的回調都會是 NoFunds
- 手續費 `feeBps` 是建構子參數（Uniswap V2 填 30、PancakeSwap V2 填 25）
- owner 是部署 executor 的錢包（follower），之後不能改
- 新增 `src/interfaces/ILaunchpad.sol`（只有 `isLaunched`），demo 的 Launchpad 宣告實作它，簽名對不上會直接編譯失敗
- 持倉只記「每個代幣持有多少」和倉位數；成本等資訊放在 PositionOpened 事件裡，出場那一項需要時再加
- 對外的管理函式：`setLimits`、`withdrawEth`（只轉回 owner）、`coverDebt`（補上欠 callback proxy 的費用；
  欠費時 proxy 會拒送回調，補完才恢復）
- txHash 用 bytes32，cast 會直接印成 0x 開頭，可以直接拿去查交易；txHash 也加 indexed，trace 可以用來源交易反查回調
- 回調的第一個參數叫 `callbackSender`（和函式庫同名），不叫 rvm，避開舊版 ReactVM 的用語
- 單元測試寫在新的 `test/WingmanExecutor.t.sol`，用一般的 forge-std 測試直接假扮 callback proxy；
  假池子用「同一份 V2Pair 程式碼、但不是工廠建的」來測，證明程式碼一樣也騙不過工廠檢查；
  另外用一個會燒 gas、一個回傳格式錯的假合約，確認都回 NotFactoryPool 而不是 revert

## 留給實作
命名細節、NatSpec、測試輔助函式；量出一次買進回調用掉多少 gas，給下一項設定回調的 gasLimit
