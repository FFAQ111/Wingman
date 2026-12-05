# Wingman：不交私鑰的鏈上跟單

參加 Reactive Omni Buildathon（DoraHacks）。截止：台灣時間 2026/12/6 04:00（UTC 12/5 20:00）。
目標：12/4 先交一個能跑的版本，之後再更新。

## 比賽重點
- 報賽道 2「Set It and Forget It」。先做測試網（Base Sepolia + Reactive Lasna），README 寫明之後搬主網的計畫。
- 評分四項等權重：
  - Execution：鏈上要查得到 Reactive 交易和它觸發的回調，查不到就不評
  - Integration：Reactive 合約要做實際的事
  - Usefulness
  - Craft：程式好讀、demo 能跑、文件能讓別人重現
- 提交：公開 repo、合約地址、「來源事件 → Reactive → 回調」完整流程的交易雜湊、3 分鐘內的 demo 影片。
  地址和交易雜湊以最終部署為準：介面在 leader 出場那一項已定成最終版，止盈止損改的是邏輯，仍要重新部署
- 原則：核心迴圈越簡單越好，不要堆流程，不加任何鏈下 bot 或伺服器

## 產品
跟單一個「聰明錢」錢包（leader）的迷因幣交易：
- leader 買進 → 跟買和 leader 一樣多的 WETH，但不超過單筆上限（想讓我們花 X，造假者得先替 leader 花 X，不過先拉盤再倒貨能拿回大部分，見已知限制），自動掛止盈止損
- leader 把幣轉出 → 全部跟著出場
- 價格碰到止盈／止損 → 賣出
- 跟單資金平常留在使用者錢包，靠 WETH 授權額度控制上限；持倉放在使用者自己的 executor；賣出所得只轉回 owner

## 目錄地圖
```
src/
  WingmanReactive.sol      Lasna：訂閱、判斷、請求回調
  WingmanExecutor.sol      Base Sepolia：回調合約，抵達時重新檢查，直接對池子交易
  libraries/
    PoolPrice.sol          兩邊共用的價格計算：現價、碰線判斷、leader 賣完後的估算 E
  interfaces/
    IWingmanExecutor.sol   跨鏈介面：回調函式和事件只定義在這裡
    IUniswapV2.sol         V2 的 Swap / Sync 事件和池子、工廠函式
    IWETH.sol              WETH9 的 deposit、withdraw（demo 用；測試網用預部署的 WETH）
    ILaunchpad.sol         白名單發射平台的 isLaunched（防貔貅盤）
  demo/                    測試市場（0.8.29 自己寫的最小版）：MemeToken（迷因幣）、Launchpad（發射平台）、
                           V2Factory / V2Pair（工廠、池子）、讓 demo 帳號用原生 ETH 買賣的最小 V2Router
script/
  Config.sol               固定常數，每個附官方來源
  DemoConfig.sol           demo 的金額和限額（自己選的數字，測試和部署腳本共用，WingmanExecutor.t.sol 驗證）
  Rehearsal.sol            06、07、08 預演共用：狀態名稱、從 log 讀出 CallbackHandled 的狀態
  01_*.s.sol …             依部署順序編號；06 leader 買進、07 leader 賣出、08 market 拉盤（止盈），廣播前都先在 fork 上預演回調
  trace.sh                 追蹤完整流程、量延遲（bash＋cast，靠 CallbackHandled 裡的來源 txHash 串起來）
test/
  EndToEnd.t.sol           一次跑完整個迴圈（reactive-test-lib@omni）
  WingmanExecutor.t.sol    executor 的單元測試（直接假扮 callback proxy）
  PoolPrice.t.sol          價格計算的單元測試（含 E 不會比真的賣完更樂觀的 fuzz）
  WingmanReactive.t.sol    WingmanReactive 的單元測試（reactive-test-lib@omni，假池子發 Swap 和 Sync、假代幣發 Transfer、
                           假 executor 記錄回調並發持倉事件）
  DemoMarket.t.sol         測試市場的單元測試
  UniswapV2Layout.t.sol    Swap / Sync 的 topic 寫死成主網值，ERC-20 Transfer 照標準
  mocks/                   測試用替身：WETH9、會回呼池子的重入代幣、假 callback proxy、假池子、
                           發 Swap 和 Sync 的假池子、發 Transfer 的假代幣、記錄回調並能發持倉事件的假 executor
```

## 常用指令
```
forge build
forge test -vv
forge test --match-test <名稱> -vvvv     # 單一測試，看完整呼叫過程
forge test --gas-report
bash script/trace.sh <交易雜湊>
bash script/trace.sh --status          # 06 之前、每次改 .env 之後：四個訂閱、接線、手續費、WETH；
                                      # 07、08 之前：TOKEN 的倉位要已被 Reactive 追蹤、Sync 訂閱生效；
                                      # 也顯示是否在跟單、離止盈止損多遠、有沒有待重試的跟賣
bash script/trace.sh --recent 10
# 部署前模擬（不需要私鑰，你可以自己跑）：
forge script script/<NN>_<步驟>.s.sol --rpc-url <base_sepolia 或 lasna> --sender <地址>
# 真正部署（我自己跑）：上面那行加 --account <帳號> --broadcast
```

## 依賴與設定
- 安裝（版本照 reactive-test-lib@omni 的要求鎖定）：
  ```
  forge install foundry-rs/forge-std@v1.15.0
  forge install Reactive-Network/reactive-lib-omni@v0.1.0
  forge install Reactive-Network/system-smart-contracts@8f7b902700dc1a545d11b87bfb575ac06485224a
  forge install Reactive-Network/reactive-test-lib@omni      # 一定要加 @omni，預設分支是舊版
  ```
- remappings.txt：
  ```
  reactive-test-lib/=lib/reactive-test-lib/src/
  @reactive/src/=lib/reactive-lib-omni/src/
  @system/=lib/system-smart-contracts/src/
  forge-std/=lib/forge-std/src/
  ```
- foundry.toml：solc_version = "0.8.29"、evm_version = "cancun"、via_ir = true、optimizer_runs = 200；
  在 rpc_endpoints 設好 base_sepolia 和 lasna

## 偵測規則
Reactive 只收得到事件（LogRecord），裡面沒有交易發送者（from）和附帶的 ETH（value）。
- 買進：訂閱任何 V2 池子的 Swap 事件，條件是 topic2（收款人 to）= leader。原生 ETH 買也抓得到；空投、投毒、直接轉帳不會產生 Swap。
- 賣出：訂閱任何代幣的 Transfer，條件是 topic1（付款人）= leader。只處理我們有倉位、而且金額大於 0 的
  （任何人都能對 leader 做 0 元 transferFrom，地址投毒用的就是這招）。持倉狀態從 executor 的 PositionOpened／
  PositionClosed 得知（setExecutor 時訂閱）；持倉期間動態訂閱那個池子的 Sync，記住最新儲備量（起始值是
  PositionOpened 帶的跟買後儲備量：跟買那筆的 Sync 和 PositionOpened 同一筆交易，訂閱來不及生效）。
  跟賣的基準是 E：用記住的儲備量和 leader 轉出的數量，估算「這些幣全部賣進我們的池子之後」的儲備量（PoolPrice.afterSale，
  不扣手續費，只會比真的賣完低，下限只會變鬆）。leader 自己砸多深都擋不到我們，下限只防別人在回調那幾秒內動手腳
- executor 回調抵達時要檢查：
  1. 池子是工廠登記的真池子：factory.getPair(pool.token0(), pool.token1()) == pool，排在所有轉帳之前
     （池子地址就是發出 Swap 的合約，誰都能發假的；沒驗就轉 WETH 等於送給攻擊者）。再從池子讀出哪邊是 WETH。
     token0、token1 用限制 gas 的 staticcall 讀，失敗就回 NotFactoryPool，假合約燒不光整個 gasLimit
  2. 代幣是白名單發射平台發的（防貔貅盤）
  3. leader 付的 WETH 超過門檻（造假至少要先替 leader 付這麼多；先拉盤再倒貨能拿回大部分，見已知限制）
  4. 我們的成交均價不比 leader 貴超過 maxDriftBps
  5. leader 現在還持有這個幣（已經賣了就不跟）
  6. 單筆上限、每日上限、授權額度、最多持倉數。授權額度和 owner 的 WETH 餘額先檢查，不足就 return，不要等 transferFrom revert
- 止盈止損（WingmanReactive 每收到持倉池子的 Sync）：
  - 價格是 UQ112x112（WETH ÷ 代幣 × 2^112），止盈價、止損價來自 PositionOpened；WingmanReactive 靠建構子給的 WETH 地址
    分出哪邊是 WETH。算現價、判斷碰線（剛好等於算碰到）都用 `src/libraries/PoolPrice.sol`，executor 複查也用它，兩邊不會判斷不一致
  - 一筆 Sync 最多請求一次出場，依序：碰到止盈線 → TakeProfit（基準是這筆 Sync）；碰到止損線 → StopLoss（基準見下）；
    有待重試的跟賣、價格回到 E 以上 → LeaderExit（基準仍是 E）。同一筆 Sync 請求兩次會共用 eventId，第二次被當成 Duplicate
  - 止盈、止損、跟賣重試各自冷卻 20 秒（`COOLDOWN`，Lasna 的 block.timestamp）；leader 的每筆轉出都立刻請求，不受冷卻限制
  - 止損的基準：跌破時用跌破前那一筆的價格；之後價格一直在線下，每滿 20 秒換成那 20 秒裡記錄到的最高價；回到線上就清掉。
    每一筆 Sync 都更新，不管有沒有送請求。止損要賣在某個低價，那個價格得在線下撐滿 20 秒
  - Reactive 不需要知道跟賣有沒有被擋：成交的話 PositionClosed 幾秒內就回來、清掉追蹤，比冷卻短
  - executor 抵達時：止盈要現價還在止盈線上（不看下限）；止損要現價還在止損線下、而且不低於下限；都不成立回 TriggerNotMet
- 已知限制（寫進 README）：
  - 願意花超過門檻的錢替 leader 買的人仍能造假，而且錢拿得回來：先大買拉盤、再替 leader 買（成交價已被拉高，maxDriftBps 照過），
    等我們跟買後倒貨，替 leader 花的錢大多回到手上，還分走我們的跟買金額。跟買單筆超過拉盤前池子 WETH 深度約 0.5% 就有賺頭
    （要先投入數倍於池子的資金、扛到回調抵達）；demo 的單筆是池子的 2%。executor 看不到拉盤前的價格，按儲備量比例設上限也沒用
    （拉盤灌大了儲備量），止盈止損的 Sync 是開倉後才訂閱，一樣看不到。損失上限：每個倉位 maxPerTrade、每天 dailyCap
  - 經由「先收幣再轉發」的路由買的單偵測不到
  - 多跳路由不跟
  - 任何合約都能發出收款人是 leader 的假 Swap，可以拿來燒回調費：executor 會擋下，讀假池子的 gas 也有上限，
    但每個假事件仍要付一次回調費，累積起來足以耗盡預付費用、讓服務停擺
  - 白名單發射平台誰都能發幣：有人可以發自己的幣、替 leader 買一點（剛好超過門檻），讓我們跟買、占滿持倉名額，
    之後真正的跟單都會被 MaxPositions 擋下
  - leader 直接收 WETH 的賣單也會通過 Reactive 的形狀篩選，到 executor 才判成 NotBuy，每次多付一筆回調費
    （要等 PairCreated 那一項才省得掉）
  - leader 任何一筆轉出（再小也算）都會讓我們全部出場；leader 只賣一部分，我們也全賣
  - Reactive 要收到 PositionOpened 才知道有這個倉位；那時它若欠費停擺，這個倉位就不會自動出場，只能手動平倉
  - leader 的轉出如果比我們的 PositionOpened 先被 Reactive 處理，那筆轉出會因為「沒有倉位」被忽略，倉位留著。
    例如 leader 在同一個區塊、我們跟買之前先賣掉一部分（餘額仍夠，跟買照樣成交）；網路若不照區塊順序處理事件也會發生
    （官方文件沒查到順序保證）。同一筆交易裡的 Sync 若比 leader 的 Transfer 先被處理，E 會把 leader 的賣單算兩次：
    E 偏低、下限變鬆，被夾的空間變大，但不會擋住出場
  - leader 的轉出不是賣進我們的池子（轉到自己另一個錢包、賣到別的池子）時，E 會偏低、下限變鬆，最差等於設成 100%；不會擋住出場
  - 跟賣被擋下後，要等冷卻結束、有一筆 Sync 的價格回到 E 以上才重試；一直回不到 E，就交給止損、止盈或手動平倉
  - 只有新的 Sync 進來才會檢查觸發條件：冷卻期間錯過的觸發，要等池子的下一筆交易。有人在同一筆交易裡拉高再砸回
    （或砸低再買回），可以讓止盈或止損白觸發一次（executor 的複查會擋下），並讓那一種冷卻 20 秒
  - 止損最低可能賣在止損價 ×（1 − exitSlippageBps）左右（demo：止損價的 80%）：對方先把價格壓到線的上方、讓 WingmanReactive
    記下，再一筆砸過線。要我們賣得更低，那個價格得在線下整整撐 20 秒，期間任何人都能撿便宜
  - 止損跟不上太快的跌勢：一筆交易就跌得比下限還深時，第一次止損會被擋下，要等 20 秒後的下一筆交易才賣得掉，之後一直沒人交易
    就賣不掉（多半是價格已經接近 0 的跑路盤）；每 20 秒跌超過下限（demo 20%）的連續急跌裡，基準一直是上一個視窗的最高價，
    要等跌勢放緩才賣得掉
  - 冷卻和止損視窗量的是 Lasna 的時間（react() 執行時的 block.timestamp），不是 Base 上交易發生的時間。Reactive 處理延遲
    不均時，視窗可能比實際長，也可能比實際短：Base 上只隔 0.2 秒的兩筆 Sync，若 Lasna 在中間卡了 20 秒才處理第二筆，
    深砸價只撐 0.2 秒就會變成基準。對方控制不了 Lasna 的延遲，只能碰運氣
  - 每 20 秒在同一筆交易裡把價格買高（仍在止損線下）再賣回，可以讓每個視窗的最高價都偏高、止損一直被擋（每次回
    ExitSlippage，多付一次回調費）。對方每次都要付來回的手續費、沒有獲利；owner 可以手動平倉。這是「視窗取最高價」的代價
  - leader 倒貨那筆交易同時跌破止損時，會請求兩次出場，後到的回 NoPosition，多付一次回調費
  - 停止跟單（stopFollowing）後，偵測 leader 轉出的 Transfer 訂閱還在：沒有倉位時，leader 每轉出一筆代幣仍要付一次 react() 費用
  - 持倉期間池子的每筆交易（Sync）、leader 的每筆轉出（任何代幣）都觸發一次 react()，都要付 lREACT；
    任何人都能呼叫被追蹤池子的 sync()，讓 WingmanReactive 每次多付一筆
  - 出場在容許滑價內會被夾：觸發出場的 Transfer、Sync 是公開訊號，回調要幾秒才到，有人可以先砸盤（不超過容許範圍）、
    讓我們照樣賣出、再買回。每次出場最多被夾走約 exitSlippageBps（demo 20%）；leader 自己的賣單已經算進 E，不占用這個範圍。
    Base 沒有公開的交易池也擋不了：攻擊者看的是已經上鏈的事件，不必看到我們的交易
  - 出場基準可能是舊的：從跟買到 Sync 訂閱生效之間、或 WingmanReactive 欠費暫停期間的 Sync 都收不到，E 和止損基準
    就從舊的儲備量算。07、08 的預演用池子現在的儲備量，`trace.sh --status` 會比對兩者
  - WingmanReactive 漏掉 PositionClosed（例如當時欠費）時追蹤清不掉：leader 之後轉出那個幣都多一筆回調費
    （NoPosition），Sync 也繼續扣 lREACT，價格在 E 以上時每 20 秒還多一次跟賣重試；owner 用 untrack(token) 清掉

## 交易方式
- executor 不經過 router，直接對池子交易：
  - 買進：transferFrom 把 WETH 從 owner 直接轉進池子，代幣給 executor
  - 賣出：把代幣轉進池子，WETH 直接給 owner
  - WETH 從頭到尾不會停在 executor
- 成交量用池子儲備量和手續費自己算；手續費是參數（Uniswap V2 0.3%、PancakeSwap V2 0.25%）
- 最少收到多少要用外部基準，不能只看當下儲備量：買進用 leader 成交價 ×（1 + maxDriftBps）；跟賣和止損用 Reactive
  給的基準（跟賣是 E、止損是止損基準）算出的量 ×（1 − exitSlippageBps），不到就不賣、回 ExitSlippage、倉位留著。
  exitSlippageBps 是使用者自己的選擇：100% 就是一定賣（預設 20%，配合測試網淺池子）。基準量四捨五入成 0（E 極端悲觀）
  等於沒有下限、照賣；payload 的儲備量有一邊是 0 才拒絕（Reactive 不會送這種）。止盈不看下限，抵達時還在線上就賣
- owner 用 closePosition(token, minWethOut) 手動平倉，所得只轉回 owner：自動出場被擋時的退路（回調不會自己重試）
- 池子換不到 WETH 時，owner 用 withdrawPosition(token) 把整個倉位的代幣不賣、直接轉回 owner。兩種手動平倉都發
  PositionClosed，WingmanReactive 照常停止追蹤、取消 Sync 訂閱
- WingmanReactive 的 owner 函式：stopFollowing() 取消 leader 的 Swap 訂閱、不再跟買，倉位照常出場；resumeFollowing()
  用相同參數重新訂閱；untrack(token) 在漏掉 PositionClosed 時清掉追蹤、取消 Sync 訂閱（倉位其實還開著的話要自己平倉）
- swap 的 data 參數傳空值

## Reactive Omni 寫法
- 只用新版：依賴 reactive-lib-omni；範例只看 reactive-smart-contract-demos 的 omni 分支
- 禁止舊版寫法：vmOnly、rnOnly 修飾符；emit Callback；系統合約 0x…fffFfF；舊版 reactive-lib；ReactVM
  （這裡說的是 Reactive 的舊 API，Foundry 的 vm.prank 等 cheatcode 照常使用）
- lib/ 只讀用得到的檔案，不要整包翻
- SYSTEM = 0x8888888888888888888888888888888888888888；react(LogRecord) 加 onlySystem
- 訂閱：SYSTEM.subscribe(chainId, contract, topic0, topic1, topic2, topic3)
  - 萬用字元是 0、address(0)、REACTIVE_IGNORE
  - 至少要有一個具體條件；只能做等值比對
  - unsubscribe 的參數必須和 subscribe 完全相同
- 回調：SYSTEM.requestCallbackV_1_0({chainId, recipient, gasLimit, payload})
  - payload 第一個參數是 address，傳 address(0) 佔位，網路會換成 Reactive 合約地址
- 回調函式同時加 onlyServiceProvider 和 onlyCallbackSender(rvm)，兩道都不能拿掉
- 條件不符就 return，不要 revert（revert 和失敗的回調照樣收費）
- 回調合約授權的 Reactive 地址是 immutable。部署順序：Reactive → executor → setExecutor
- 兩個合約都繼承 AbstractPayer，從自己的餘額付手續費：Reactive 合約付 lREACT，executor 付 ETH。部署時要注資，欠費會無聲停擺。
  剩下的費用都要能提領回 owner（只轉回 owner），重新部署時才拿得回來：executor 的 ETH、Reactive 合約的 lREACT
- LogRecord 沒有時間戳也沒有 from；Base Sepolia 0.2 秒一個區塊，計時一律用 block.timestamp。
  測試裡記時間要用 vm.getBlockTimestamp()：via-IR 會在 vm.warp 之後重讀存在區域變數裡的 block.timestamp
- 每個事件用整筆 LogRecord 的雜湊 keccak256(abi.encode(log)) 當唯一編號，executor 只處理一次，在任何外部呼叫之前就標記。
  鏈上靠 txHash + logIndex 保證唯一；測試裡這兩個都是 0，靠事件內容區分，所以同一個區塊做兩次一模一樣的操作，中間要 vm.roll
- 兩個測試鎖住這個行為：同一區塊兩筆不同的 leader 買單，eventId 不同；同一筆 LogRecord 重送，eventId 相同且 executor 只處理一次
- 每個回調都發 CallbackHandled(eventId, 來源 txHash, logIndex, 狀態)：狀態標明成交或被哪一條檢查擋下；
  回調交易直接指回來源交易，評審查得到、trace 用 bash＋cast 就能串起來、也方便量延遲。
  Status 之後只往後加，不插隊、不改順序（trace 靠數字解讀）

## 地址與常數
- 固定常數只寫在 script/Config.sol，每個附官方來源網址；部署前到 dev.reactive.network 再確認，不要憑記憶
- 部署出來的地址存在 .env，腳本之間靠它傳遞（forge 會自動讀 .env，終端機指令要先 source）；最後抄進 README
- .env 不放私鑰；RPC 網址如果含 API key，.env 一樣不能 commit
- 取得測試幣、水龍頭的步驟寫在 README
- 測試幣（2026-12-04 領完當天額度）：follower 約 0.035 ETH + 2 lREACT、market 0.03 ETH、leader 0.01 ETH，
  池子流動性和示範金額都要配合（DemoConfig）。Coinbase 水龍頭每次 0.0001 ETH、24 小時最多 0.1 ETH
- 測試網重複試跑時，每次都用新發的幣：還有倉位的幣會被 Holding 擋下；倉位在 leader 出場、止盈止損、closePosition 或 withdrawPosition 後關閉，
  沒關的仍占名額，持倉滿了（MaxPositions）就用 setLimits 調高上限
- 重新部署時，舊的 WingmanReactive 只要還有 lREACT 就會繼續回調舊 executor：先撤銷舊 executor 的 WETH 授權
  （不然 leader 的下一筆買單會讓舊 executor 動用 WETH），再用 withdrawEth 領回舊 executor 的 ETH、用 withdraw
  提光舊 WingmanReactive 的 lREACT（讓它停擺）。新版 executor 的倉位可以先用 closePosition 賣掉，賣不掉時用
  withdrawPosition 領回代幣（12/5 之後部署的版本才有）；12/4 那一版
  沒有這個函式，裡面的代幣拿不出來（都是 demo 幣，不處理）。12/5 之後的 WingmanReactive 可以先 stopFollowing()
  停掉跟買，倉位收完再提光 lREACT

## 安全規則
- 私鑰存在 Foundry keystore，有三個帳號：follower、leader、market。你不讀、不印、不要求我貼出來。
- 會送交易的指令（--broadcast）列給我，我自己執行；編譯、測試、查詢、不廣播的模擬可以你自己跑
- 合約不能有「把錢轉到任意地址」的功能。例外：AbstractPayer 的 pay() / coverDebt() 只會付給 Callback Proxy 或系統合約
- owner 的提領只能轉回 owner

## 慣例
- 回答用中文；程式碼（含註解）、commit 訊息、README 用英文
- 每完成一個階段就自己 commit，附英文訊息
- 跨鏈介面只定義在 IWingmanExecutor：payload 用 abi.encodeCall 組，訂閱用事件的 .selector；池子的事件從 IUniswapV2 繼承。改了簽名會直接編譯失敗。
- 有一個測試把 Swap、Sync 的 topic0 和收款人位置（topic2）寫死成 Uniswap V2 主網的值，確保搬主網時訂閱還對得上

## 進度
- 每做完一項：勾掉、commit，然後告訴我可以 /clear。開新對話從第一個沒勾的開始。
- 標 Fable 的項目在另一個 Fable 視窗做：主視窗寫好要貼過去的指示；審查時 Fable 只讀、只列問題，改由主視窗做；兩個視窗不要同時改檔案或 commit。

12/4 前（第一版）：
- [x] 測試市場：迷因幣、發射平台、工廠、池子、router，加上 IUniswapV2 和寫死 topic0 的測試
- [x] executor 買進
- [x] Reactive 訂閱 Swap、請求回調
- [x] EndToEnd 買進測試（含兩個 eventId 測試）
- [x] 部署前審查 executor 和 Reactive（Fable）。重點：WingmanExecutor._poolToken 的 assembly
      （呼叫失敗、回傳不是剛好 32 bytes、位址的高位元不是 0）。
      兼做「Reactive 訂閱 Swap」那一項（Native 執行）的整體檢查，那一項做完不另外審；
      一併看 .superpowers/sdd/2026-12-04-reactive-swap/progress.md 裡的 Ruling
- [x] 部署腳本和 trace，測試網跑通第一次「Swap → Reactive → 回調」。審查提醒：
      executor 的建構子不收 ETH，部署後要另送一筆 ETH 注資；沒注資時第一筆回調仍會成交，但留下欠費，之後全被 proxy 以 InDebt 擋下，
      直到 coverDebt。feeBps 用 DemoConfig.FEE_BPS：低於池子實際費率時每次買進都在池子的 K 檢查 revert，而且不發 CallbackHandled

12/6 前：
- [x] leader 轉出 → 全部出場（同時給 V2Router 加 sell(token, minOut)、buy 加 minOut、IWETH 補 withdraw，附測試；
      demo 的 leader 賣出和砸盤要用）
- [ ] 止盈止損（Sync 追蹤和欄位已在 leader 出場那一項做好；剩下比價觸發、冷卻時間、executor 抵達時的現價複查、
      WingmanReactive 加 WETH 地址；要重新部署）。順便加 WingmanReactive 的 owner 函式（leader 出場審查第 4 項）：
      清除某個幣的追蹤並取消 Sync 訂閱（漏掉 PositionClosed 時用；可和下面「取消訂閱停止跟單」一起做）。
      第 3 項（換不到 WETH 的倉位）已由 executor 的 withdrawPosition 解決
- [ ] README、架構圖、demo 影片（Fable）。README 寫明 exitSlippageBps 預設 20% 是配合測試網淺池子的值
      （比照 maxDriftBps）；影片主動講一句：跟著 leader 進出一趟約虧 5.4%，是淺池子的手續費和價差造成的；
      止盈做完後，影片主打「價格上漲後自動止盈」

待決定：
- Reactive 訂閱工廠的 PairCreated、只認登記過的池子，擋掉假事件的回調費（第一版不做；demo 的 V2Factory 目前沒發 PairCreated，要補）
- 交件前：CLAUDE.md 要不要翻成英文
