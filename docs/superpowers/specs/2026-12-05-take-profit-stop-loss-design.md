# 止盈止損：設計

日期：2026-12-05　狀態：已確認

## 目的
賽道 2「Set It and Forget It」：倉位開了之後不用盯盤。價格漲到止盈、跌到止損會自動賣，leader 出場也一定跟得出去。
影片主打「價格上漲後自動止盈」。評分上，Integration 多了 Reactive 合約真正在做的事（每筆 Sync 比價、記住被擋下的跟賣並重試），
Execution 多一條查得到的流程：別人的交易 → Sync → Reactive → 止盈回調。

這一項同時補上 leader 出場那一項留下的缺口：leader 自己砸太深時跟賣會被擋、被擋後不會重試；再加兩組 owner 函式
（停止／恢復跟單、清除單一幣的追蹤）。合約要重新部署，所有證據在新合約上重跑。

## 目標
1. 止盈止損觸發：WingmanReactive 每收到持倉池子的 Sync，用共用公式算現價，和 PositionOpened 帶來的止盈價、止損價比；
   碰到就請求 `onExit`（TakeProfit／StopLoss）。止盈、止損各自冷卻 20 秒
2. 跟賣的基準改成「leader 這筆賣完之後」（做法 C）：收到 leader 的 Transfer 時，假設轉出的數量全部賣進我們的池子、
   不扣手續費，算出賣完後的儲備量 E，當跟賣的基準
3. 跟賣被擋下會重試（限價單）：WingmanReactive 記住 E；冷卻結束後，只要有一筆 Sync 的價格回到 E 以上，就用同一個 E
   再請求一次跟賣，直到 PositionClosed
4. executor 依 kind 判斷：止盈只看「現價還在止盈線上」；止損看「現價還在止損線下」再加下限；跟賣只看下限（基準 E）。
   新狀態 TriggerNotMet
5. 共用 library：現價公式、碰線判斷、E 的估算。WingmanReactive、executor、07 的預演都用它
6. WingmanReactive：建構子加 WETH；owner 的 `stopFollowing()`／`resumeFollowing()`、`untrack(token)`
7. 腳本：02 帶 WETH；07 的預演改用 E；新增 08（market 拉盤，含止盈預演）；trace.sh 跟上
8. 重新部署（02～04），在新合約上跑兩輪：05 → 06 → 08（止盈）、05 → 06 → 07（跟賣）；地址和交易雜湊記進這份文件；
   Basescan 驗證原始碼

## 非目標
- 在測試網示範止損（測試涵蓋；影片主打止盈）
- 用 Reactive 的 cron 訂閱定時重試（每次觸發都要付 react() 的費用）
- PairCreated 過濾、部分出場
- 驗證 Lasna 上 WingmanReactive 的原始碼（沒查到可用的驗證服務）
- README、架構圖、影片（下一項）

## 反目標（做了就算失敗）
- 任何把錢轉到 owner 以外地址的路徑（AbstractPayer 付給 callback proxy／系統合約的除外）
- WETH 或賣出所得停在 executor
- 回調用 revert 表示條件不符
- 改 IWingmanExecutor 的事件或 struct（Status 只往後加）
- 同一組儲備量，Reactive 算出碰到線、executor 算出沒碰到（或反過來）：每次冷卻結束都會白付一次回調費

## 做法：出場的價格下限

| | 做法 | 結果 |
|---|---|---|
| A（不採用） | 跟賣、止損都照當下價格賣，拿掉 exitSlippageBps | 被夾沒有上限。用 demo 數字算：手上有池子四分之一代幣的人先砸、等我們賣完再買回，我們少拿 36%，他淨賺約我們倉位的三成。Base 的交易池不公開也擋不了：觸發出場的 Transfer、Sync 已經上鏈，對方不必看到我們的交易 |
| B（不採用） | 保留 exitSlippageBps 讓使用者選（100% = 一定賣），基準照舊是 leader 賣出前的儲備量 | 改動最少，但設了下限的人，leader 自己砸太深時跟賣照樣被擋。例：進場 1.0、漲到 1.4，leader 砸到 0.98；基準 1.4 算出少拿 30%，被擋；止損線 0.8 也沒碰到。leader 走了，我們還抱著 |
| **C（採用）** | B，再把跟賣的基準改成 leader 賣完之後的估算 E | leader 自己砸多深都擋不到我們；下限只防其他人在回調那約 2 秒內動手腳；使用者仍可設 100% |

C 被擋下之後沒有第二次 leader 轉出可以觸發，所以再加「限價單」式的重試（目標 3）。重試的基準一直用 E，不改成當下價格：
否則攻擊者把價格壓久一點，基準就跟著往下掉。價格一直回不到 E，就交給止損、止盈或手動平倉。

止損的基準：
- 觸發那一筆 Sync（不採用）：等於沒有下限。基準就是對方砸出來的價格，他砸多深我們就賣多低。止損可以被「獵」：一筆深砸觸發止損、
  我們照低價賣掉、他再買回；跟同一個 leader 的 Wingman 使用者越多，他一次收割得越多
- **跌破之前那一筆（採用）**，再加一個 20 秒的視窗：跌破時，基準是跌破之前記錄的價格。價格一直留在線下的話，每滿 20 秒，
  基準換成「這 20 秒裡記錄到的最高價」。中途回到線上就清掉，下次跌破重來（細節見 WingmanReactive）
  - 只用「前一筆」會被繞過（使用者審查時指出）：先在同一筆交易裡砸破再買回，讓止損白觸發一次、進入冷卻；冷卻結束前一秒深砸，
    再做一筆小交易。這時「前一筆」已經是深砸後的價格，深砸價只要撐約 3 秒
  - 「跌破時凍結、在線下滿 20 秒就換成當下價格」（審查建議）也會被繞過：先把價格壓到線下一點點、撐 20 秒，再在第一筆觸發前深砸，
    基準直接換成深砸價。模擬（線 0.7、下限 20%）：0 秒壓到 0.69 撐住，19.9 秒深砸到 0.30，20 秒一筆小交易 → 照 0.30 賣掉
  - 視窗取最高價：同一個模擬，20 秒時基準是 0.69，0.30 被擋；對方要把 0.30 撐滿下一個 20 秒，40 秒才賣得掉，期間任何人都能撿便宜。
    真的崩盤（一筆砸到 0.30、之後照常有交易）在約 20 秒後照賣；慢慢跌破時，跌破前那一筆就在線附近，立刻照賣
  - 代價：一筆交易就崩盤、之後沒人交易時，要等滿 20 秒後的下一筆交易才賣得掉。這種多半是價格已經接近 0 的跑路盤，早賣晚賣差不多

## 已決定（使用者定的）
- 下限採用 C。exitSlippageBps 保留，由使用者自己選，100% 就是一定賣
- 止盈：回調抵達時現價還在止盈線上才賣，不看下限
- 止損：回調抵達時現價還在止損線下才賣，下限照 exitSlippageBps；基準用「跌破之前那一筆」，加上「20 秒視窗取最高價」
  （見「做法」），擋住「先白觸發一次、冷卻結束前深砸」和「壓到線下撐 20 秒、觸發前深砸」兩種繞法
- 退路：合約和單元測試寫完時，止損視窗還沒過測試，就先拿掉它、退回「只改已知限制」，不拖到測試網那一輪
- 一筆 Sync 最多請求一次出場，不能放寬：同一筆 Sync 請求兩次，兩個 eventId 相同，第二個會被 executor 當成 Duplicate
- 跟賣：下限照 exitSlippageBps，基準是 E。被擋下就記住 E，冷卻結束後價格回到 E 以上再請求，基準仍是 E
- 止盈、止損各自一個冷卻，長度 15～20 秒
- 現價和碰線判斷放在同一個 library，兩邊共用
- 同一筆倒貨觸發兩次出場（LeaderExit 和 StopLoss）照舊保留：先到的成交，後到的回 NoPosition，多付一次回調費
- 停止跟單採用「只取消 leader 的 Swap 訂閱」：`stopFollowing()`，倉位照常出場；加 `resumeFollowing()` 用一模一樣的參數
  重新訂閱；都只有 owner 能呼叫
- 測試兩種邊界：leader 的 Transfer 不是賣進我們的池子；Reactive 手上沒有儲備量時不能除以零，當作沒有下限
- 重新部署後，06、07 在新合約上重跑，再加上止盈，所有證據指向最後那組地址；舊的雜湊只留在 leader 出場的設計文件
- Basescan 驗證原始碼：使用者自己申請 Etherscan API key、放進 .env（不貼出來）；被拒就改用 Blockscout
- closePosition、withdrawPosition 已經有了（leader 出場那一項，和 12/5 早上的 commit），這一項不動

## 合約

### 共用 library：`src/libraries/PoolPrice.sol`
價格照舊用 UQ112x112：一單位代幣（最小單位）值多少 WETH，× 2^112。
- `spot(wethReserve, tokenReserve)` = `wethReserve * 2^112 / tokenReserve`；代幣那邊是 0 時回傳 `type(uint256).max`
  （不 revert；真池子不會發生）
- `atOrAbove(price, line)` = `price >= line`、`atOrBelow(price, line)` = `price <= line`：止盈、止損、跟賣重試都用這兩個，
  「剛好等於算不算碰到」只在這裡定義一次：算
- `afterSale(wethReserve, tokenReserve, tokensIn)`：把 tokensIn 賣進池子之後的儲備量，用不扣手續費的常數乘積：
  `tokenAfter = tokenReserve + tokensIn`、`wethAfter = wethReserve * tokenReserve / tokenAfter`。
  - 手續費會留在池子裡，實際賣完的 WETH 只會比估算多，所以估算只會讓下限變鬆，不會變嚴
  - tokensIn、tokenAfter 封頂在 `type(uint112).max`（V2 的儲備量放不下更多），不會溢位
  - wethAfter 至少是 1：基準永遠不是 0（executor 把 0 當成「沒有基準」）。手上沒有儲備量時算出 (1, tokensIn)，
    基準量四捨五入成 0，等於沒有下限，也不會除以零（分母是 tokenReserve + tokensIn，tokensIn > 0）
- 判斷 WETH 在哪一邊、把池子順序的儲備量轉成（WETH、代幣）的小函式也放這裡

### executor：`onExit`
依序檢查，任何一步不過就 return 對應的狀態：
1. eventId 處理過 → Duplicate；沒處理過就標記
2. 這個幣沒有倉位 → NoPosition
3. 照池子現在的儲備量算：整個倉位能換多少 WETH（wethOut）、現價
4. 依 kind：
   - TakeProfit：現價沒有 `atOrAbove` 止盈價 → TriggerNotMet。不看下限：抵達時還在線上，我們賣到的就不會低於止盈價
     （扣掉自己的價格衝擊）
   - StopLoss：現價沒有 `atOrBelow` 止損價 → TriggerNotMet；接著看下限
   - LeaderExit：看下限
5. 下限（StopLoss、LeaderExit）：payload 的儲備量有一邊是 0 → ExitSlippage（WingmanReactive 不會送這種 payload，留著防呆）；
   否則 minOut = 用 payload 儲備量算出的量 ×（10,000 − exitSlippageBps）÷ 10,000，wethOut 低於 minOut → ExitSlippage。
   基準量算出來是 0（E 極端悲觀時會四捨五入成 0）就等於沒有下限，照賣
6. wethOut 是 0 → ExitSlippage（換不到東西就不賣）
7. 賣掉整個倉位，WETH 給 owner → Exited

和現在的差別：原本「基準量是 0 就不賣」改成「payload 的儲備量有一邊是 0 才不賣」。C 的估算在 leader 轉出極大量時，
基準量可能合理地變成 0，那時要照賣（最差等於設成 100%），不能擋下。

`Status` 往後加 `TriggerNotMet`（16）：止盈或止損的回調抵達時，價格已經回到線的另一邊。

Limits、Position、`setLimits` 不變；exitSlippageBps 的說明改成「LeaderExit、StopLoss 的下限；100% = 一定賣」。

### WingmanReactive
建構子：`constructor(uint256 tradingChainId, address leader, address weth)`，weth 不可為 0。

每個持倉的池子記一份狀態，PositionOpened 建立，PositionClosed 或 `untrack` 刪除：
- 幣的地址：不是 0 就表示在追蹤中（取代原本用 `reservesOf[pool].reserve0 != 0` 判斷）
- 止盈價、止損價（PositionOpened 帶的）
- 跟賣的待重試基準 E：照池子順序的兩個儲備量；0 表示沒有
- 止損的基準、目前這個 20 秒視窗的開始時間（0 表示價格在線上）、視窗裡記錄到的最高價（存成儲備量，之後直接放進 payload）
- 三個「最早可以再請求」的時間：止盈、止損、跟賣重試。用 `block.timestamp`（Lasna 的時間）
- `poolOf(token)`、`reservesOf(pool)` 保留成 public（trace.sh 在讀）

另加 `bool public following`（建構子設 true）、常數 `COOLDOWN = 20 seconds`。

`react()` 依 topic0 分派：

| 事件 | 處理 |
|---|---|
| Swap | `following` 是 false 就 return（取消訂閱生效前還可能收到）。其餘不變 |
| Transfer（leader 轉出，有倉位、金額 > 0） | 用記錄的儲備量和轉出數量算 E（`afterSale`），請求 LeaderExit、基準 E；記住 E，跟賣重試的時間設成現在 + 20 秒。每筆 leader 轉出都立刻請求（新的 leader 動作，不受冷卻限制），第二筆用新的 E 取代舊的 |
| Sync | 不在追蹤中就 return。先留下原本記錄的儲備量（前一筆），再記下這筆。有一邊是 0 就到此為止（真池子不會）。算現價，先更新止損基準（見下），再依序找第一個成立的，最多請求一次：① 碰到止盈線、止盈時間到了 → TakeProfit，基準是這筆 Sync；② 碰到止損線、止損時間到了 → StopLoss，基準是止損基準；③ 有 E、跟賣重試時間到了、現價 `atOrAbove` E 的價格 → LeaderExit，基準是 E。請求了哪一種，就把那一種的時間設成現在 + 20 秒 |
| PositionOpened | 記 poolOf、儲備量、幣、止盈價、止損價；訂閱 Sync |
| PositionClosed | 還在追蹤中才處理：刪掉全部、取消 Sync 訂閱。已經被 untrack 過的就什麼都不做，不重複取消 |

止損基準怎麼更新（每筆 Sync，在比價之前；價格一律用 `spot`，比線一律用 `atOrBelow`）：
- 這筆的價格在止損線上：清掉基準和視窗
- 在線下，而且原本沒有視窗（剛跌破）：基準 = 前一筆；視窗從現在開始，最高價 = 這筆
- 在線下，視窗還沒滿 20 秒：這筆比視窗最高價高，就記成最高價
- 在線下，視窗已滿 20 秒：基準 = 視窗最高價；新視窗從現在開始，最高價 = 這筆

視窗只在有 Sync 時往前走：崩盤後 5 分鐘沒人交易，下一筆進來時那個視窗早就滿了，基準就是崩盤那筆的價格（它確實撐了 5 分鐘）。
要讓止損賣在某個低價，那個價格得當上某個 20 秒視窗的最高價，也就是在線下整整撐 20 秒。

owner 函式：
- `stopFollowing()`：`following` 必須是 true；取消 leader 的 Swap 訂閱（參數和建構子完全相同），設成 false
- `resumeFollowing()`：`following` 必須是 false；用相同參數重新訂閱，設成 true
- `untrack(token)`：必須在追蹤中（否則 NotTracked）；和 PositionClosed 走同一段：刪掉全部、取消 Sync 訂閱。
  漏掉 PositionClosed 時用；倉位其實還開著的話，之後就不會自動出場，要自己 closePosition

為什麼 Reactive 不需要知道跟賣被擋：跟賣成交時 executor 發 PositionClosed，估計 3～4 秒內傳回（回調實測約 2 秒，
傳回 Lasna 再約 1～2 秒），追蹤就清掉了，比 20 秒的冷卻短。冷卻結束還在追蹤，就表示沒賣掉（被擋、或回調沒送到），這時才重試。

leader 賣出那筆交易裡，Transfer 後面緊跟著那筆賣單自己的 Sync。它的價格一定 ≥ E（實際有扣手續費），但跟賣的冷卻才剛開始，
不會重複請求。

Omni 的 subscribe、unsubscribe 只是讓系統合約發事件，owner 的交易裡呼叫也有效（setExecutor 在測試網上已經這樣訂閱成功）；
test-lib 會在下一輪 `_react` 照順序套用。

## 腳本和 trace
- DemoConfig：加 `PUMP_ETH = 0.0003 ether`；TAKE_PROFIT_BPS 5000、STOP_LOSS_BPS 3000 拿掉「暫定」；
  EXIT_SLIPPAGE_BPS 維持 2000，說明改寫（見「Demo 數字」）
- 02：建構子帶 `Config.BASE_SEPOLIA_WETH`
- 07：預演的基準改成 E：用賣出前池子的儲備量和 leader 的餘額（router 的 sell 會賣掉全部餘額）呼叫 `afterSale`
- 新增 `08_MarketPump.s.sol`（market 帳號，Base Sepolia）：用 router 買 PUMP_ETH 的 TOKEN；停止廣播後假扮 callback proxy
  呼叫 `onExit(REACTIVE, Exit{…, TakeProfit, 拉盤後的儲備量})`，不是 Exited 就 revert、什麼都不送。這筆 Swap 如果付給 LEADER
  （帳號用錯，會讓 executor 多收一次跟買回調），revert 並提示用 market 帳號
- Rehearsal.sol：狀態名稱加 TriggerNotMet
- trace.sh：STATUS_NAMES 加 TriggerNotMet；「Leader trade」的標籤改成不限 leader 的說法（止盈的源頭是別人的交易）；
  `--status` 多一行「Following」（`following()` 是 false 就報 PROBLEM：leader 買進不會被跟）；「Position in TOKEN」那一行
  加上現價離止盈、止損各差多少，以及有沒有待重試的跟賣
- 手動平倉、停止跟單、untrack 不另寫腳本：README 寫 `cast send` 指令

## Demo 數字
用 V2 公式（含 0.3% 手續費）和 DemoConfig 估算，測試裡用實際合約再確認：
- 拉盤：demo 跟買之後，market 買 0.0003 ETH，現價到我們均價的 1.68 倍，碰到止盈（+50%）。
  跟單的 0.00002 WETH 賣回約 0.0000327，賺 64%
- 跟賣：demo 的 leader 賣出後，以 E 當基準，我們實際拿到的比基準多 0.7 bps（原本的基準是少拿 484 bps）。
  leader 一次倒掉 4 倍的情境：原本少拿 1700 bps，以 E 當基準多拿 2.7 bps
- exitSlippageBps 預設 20% 不變，理由改了：leader 自己的賣單已經算進 E，20% 全部留給「其他人在回調那約 2 秒內的交易」，
  配合測試網的淺池子（比照 maxDriftBps）。調低可以縮小被夾的空間，代價是更容易被擋、要等重試；設 100% 就是一定賣。
  原本從「4 倍倒貨」推出 2000 的測試改寫成：同樣的 4 倍倒貨，以 E 當基準照樣 Exited；以賣出前的儲備量當基準，2000 以下會被擋

## 測試
- PoolPrice（新檔）：spot 的公式、代幣那邊是 0；atOrAbove／atOrBelow 剛好等於時成立；afterSale 符合不扣手續費的常數乘積、
  實際在 V2 池子賣完後的 WETH ≥ 估算、tokensIn 極大時封頂不溢位、儲備量是 0 時得到 (1, tokensIn)
- WingmanExecutor.t.sol：
  - TakeProfit：現價在線上 → Exited，payload 的基準遠高於現價也照賣；剛好等於止盈價 → Exited；跌回線下 → TriggerNotMet、倉位不動
  - StopLoss：現價在線下 → 依下限 Exited／ExitSlippage；回到線上 → TriggerNotMet
  - LeaderExit：基準量算出來是 0（極端的 E）→ 照賣；payload 的儲備量有一邊是 0 → ExitSlippage（原本的防呆測試保留）
  - demo 數字：4 倍倒貨的測試改寫（見上一節）
- WingmanReactive.t.sol：
  - 建構子拒絕 WETH 為 0；PositionOpened 記下止盈價、止損價
  - Sync 碰到止盈 → TakeProfit，基準是這筆 Sync，剛好等於也算；碰到止損 → StopLoss；都沒碰到 → 不請求
  - 止損基準：
    - 慢慢跌破 → 立刻請求，基準是跌破前那一筆
    - 審查的攻擊順序（白觸發、冷卻結束前一秒深砸、再一筆小交易）→ 那次請求帶的是深砸前的基準
    - 壓到線下撐 20 秒、觸發前深砸 → 基準是撐住的價格，不是深砸價；深砸價再撐滿 20 秒 → 下一次請求的基準才是深砸價。
      這是唯一分得出「視窗取最高價」和「滿 20 秒換成當下價格」的測試
    - 視窗內有人把價格買高 → 視窗最高價跟著變高，下一個基準是買高後的價格
    - 真崩盤（一筆砸到底、之後照常交易）→ 滿 20 秒後基準換成崩盤後的價格
    - 回到線上 → 清掉，下次跌破用新的前一筆
  - 冷卻：20 秒內同一種不重複請求，20 秒後再碰到就再請求；止盈和止損分開算（止盈剛請求過，價格崩到止損線下，止損照樣請求）
  - 一筆 Sync 最多請求一次
  - leader 轉出 → LeaderExit，基準是 E（不是記錄的儲備量）；之後價格低於 E → 不重試；冷卻內 ≥ E → 不重試；冷卻後 ≥ E →
    重試，基準仍是同一個 E；第二筆 leader 轉出用新的 E
  - 邊界：leader 轉到自己另一個錢包（池子價格沒動）→ 照樣請求，E 偏低；PositionOpened 帶的儲備量是 0 時 leader 轉出 →
    不 revert、基準是 (1, 轉出數量)；Sync 有一邊是 0、leader 轉出極大量 → react() 都不 revert
  - PositionClosed 清掉全部，之後的 Sync 不比價、不重試；untrack 之後再收到 PositionClosed 不重複取消訂閱
  - untrack：只有 owner、沒在追蹤時 revert、取消 Sync 訂閱的參數和訂閱時相同
  - stopFollowing／resumeFollowing：只有 owner、重複呼叫 revert、取消和重新訂閱的參數都和建構子相同；停止後才到的 Swap
    不請求跟買；恢復後照常跟
  - 新路徑的 react() gas 都遠低於上限
- EndToEnd.t.sol：
  - 止盈：leader 買 → 跟買 → market 拉盤 → TakeProfit → Exited，follower 拿回的比付出的多
  - 止損（慢慢跌破）：有人在 leader 之前先買進，跟買後分幾筆賣，跌破那一筆離前一筆不遠 → StopLoss → Exited
  - 止損（真崩盤）：同一個人一次倒光，價格停在線下 → 第一次被下限擋下；20 秒後下一筆交易 → StopLoss → Exited
  - 止損被獵：有人一筆深砸到止損線下 → 止損被下限擋下（ExitSlippage）；他買回後倉位還在
  - leader 砸得比下限深（審查的例子）→ 照樣 Exited（C 之前是 ExitSlippage）
  - 被夾後重試：leader 賣出後，攻擊者在回調前砸過下限 → ExitSlippage；攻擊者買回；20 秒後下一筆 Sync → 重試 → Exited
  - leader 把幣轉到自己另一個錢包 → 照樣 Exited
  - stopFollowing 後 leader 買進不跟；resumeFollowing 後照常跟
- DeployScripts.t.sol：08 加進「拒絕錯的鏈」；Base Sepolia fork 跑完 07 後，再發一個新幣跑 06 → 08，確認 Exited、
  倉位清掉、owner 拿回的 WETH 比跟買付的多；Lasna fork 的 02 帶 WETH

## 測試網
1. 舊部署收尾（CLAUDE.md「重新部署時」）：撤銷舊 executor 的 WETH 授權、`withdrawEth` 領回舊 executor 的 ETH、
   `withdraw` 提光舊 WingmanReactive 的 lREACT（約 0.93）
2. 02 → 03（加 `--verify`）→ 04 → `trace.sh --status`
3. 止盈：05 → 06 → `trace.sh <06>` → `--status`（TOKEN 在追蹤、Sync 訂閱生效）→ 08 → `trace.sh <08>`，應該看到 Exited
4. 跟賣：05 → 06 → `trace.sh <06>` → `--status` → 07 → `trace.sh <07>`
5. 市場合約（01 沒有重新部署）用 `forge verify-contract` 補驗證；Etherscan 拒絕就改用 Blockscout
6. 合約地址、三條流程（跟買、止盈、跟賣）的交易雜湊、實收費用記進這份文件；README 只放這一組

資金：follower 約 0.81 + 領回 0.93 ≈ 1.74 lREACT，02 帶 1 lREACT，兩輪約 0.15；market 兩次 launch 0.002 ETH + 拉盤 0.0003；
leader 兩次買 0.00005 ETH。

## 已知限制（更新 CLAUDE.md，之後寫進 README）
拿掉：
- 「leader 自己砸出的價差超過 exitSlippageBps 時，出場會被擋」：C 解決了

改寫：
- 被夾：每次出場最多被夾走約 exitSlippageBps（demo 20%）。leader 自己的賣單已經算進基準，不再占用這個範圍。
  Base 的交易池不公開也擋不了：觸發出場的 Transfer、Sync 已經上鏈，對方不必看到我們的交易
- 漏掉 PositionClosed：除了 leader 之後的轉出、Sync 多付費用，價格在 E 以上時每 20 秒還會多一次跟賣重試（回 NoPosition）；
  owner 用 untrack 清掉

新增：
- leader 的轉出不是賣進我們的池子（轉到自己另一個錢包、賣到別的池子）時，E 會偏低、下限變鬆，最差等於設成 100%；不會擋住出場
- 跟賣被擋下後，要等冷卻結束、有一筆 Sync 的價格回到 E 以上才重試；一直回不到 E，就交給止損、止盈或手動平倉
- 只有新的 Sync 進來才會檢查觸發條件：冷卻期間錯過的觸發，要等池子的下一筆交易。有人在同一筆交易裡拉高再砸回
  （或砸低再買回），可以讓止盈或止損白觸發一次（executor 的複查會擋下），並讓那一種冷卻 20 秒
- 止損最低可能賣在止損價 ×（1 − exitSlippageBps）左右（demo：止損價的 80%）：對方先把價格壓到線的上方、讓 WingmanReactive
  記下，再一筆砸過線。要我們賣得更低，那個價格得在線下整整撐 20 秒，期間任何人都能撿便宜
- 止損跟不上太快的跌勢：一筆交易就跌得比下限還深時，第一次止損會被擋下，要等 20 秒後的下一筆交易才賣得掉，之後一直沒人交易
  就賣不掉（多半是價格已經接近 0 的跑路盤）；每 20 秒跌超過下限（demo 20%）的連續急跌裡，基準一直是上一個視窗的最高價，
  要等跌勢放緩才賣得掉
- 視窗量的是 Lasna 的時間（react() 執行時的 `block.timestamp`），不是 Base 上交易發生的時間。Reactive 處理延遲不均時，
  視窗可能比實際長，也可能比實際短：Base 上只隔 0.2 秒的兩筆 Sync，若 Lasna 在中間卡了 20 秒才處理第二筆，深砸價只撐
  0.2 秒就會變成基準。對方控制不了 Lasna 的延遲，只能碰運氣（實作後的審查更正了原本「不會變短」的說法）
- 每 20 秒在同一筆交易裡把價格買高（仍在止損線下）再賣回，可以讓每個視窗的最高價都偏高、止損一直被擋（每次回 ExitSlippage，
  多付一次回調費）。對方每次都要付來回的手續費、沒有獲利；owner 可以手動平倉。這是「視窗取最高價」的代價
- 同一筆交易裡的 Sync 若比 leader 的 Transfer 先被處理，E 會把 leader 的賣單算兩次：E 偏低、下限變鬆，不會擋住出場
- leader 倒貨那筆交易同時跌破止損時，會請求兩次出場，後到的回 NoPosition，多付一次回調費
- 停止跟單後，偵測 leader 轉出的 Transfer 訂閱還在：沒有倉位時，leader 每轉出一筆代幣仍要付一次 react() 費用

## 我做的決定
使用者審過這一節（12/5），沒有異議。
- 冷卻 20 秒（使用者給的範圍是 15～20，取上限）：從觸發到 PositionClosed 傳回 Lasna 估計 3～4 秒，20 秒留了測試網延遲的餘裕；
  設太短的後果只是多付一次回調費
- 一筆 Sync 最多請求一次出場，順序：止盈、止損、跟賣重試
- leader 的每筆轉出都立刻請求（不受冷卻限制），並用新的 E 取代舊的
- executor 只在 payload 的儲備量有一邊是 0 時才拒絕；基準量算出來是 0 就照賣。E 的 WETH 那邊至少是 1
- exitSlippageBps 預設維持 20%，理由改寫
- 止盈 +50%、止損 −30% 不變；拉盤 0.0003 ETH
- 名稱：新狀態 TriggerNotMet；新腳本 08_MarketPump；library PoolPrice，放在 src/libraries/
- untrack 之後才到的 PositionClosed 什麼都不做
- 「在追蹤中」改用「記了幣的地址」判斷
- 測試網不示範止損
- 止損基準的 20 秒視窗取最高價，取代審查建議的「在線下滿 20 秒就換成當下價格」：後者擋得住審查的攻擊順序，但擋不住
  「壓到線下撐 20 秒、觸發前深砸」（見「做法」的模擬）。合約比審查估的多約 10 行，測試多 1 個

## 留給實作
命名細節、NatSpec、storage 的排法（三個時間可以和幣的地址擠在同一個 slot）、測試輔助合約、`--status` 新增那幾行的格式、
08 的預演怎麼產生 eventId、EndToEnd 裡讓價格崩盤的確切金額、CLAUDE.md 的更新（偵測規則、交易方式、已知限制、目錄地圖、
待決定、進度）

## 實作後的審查（Fable，2026-12-05）
範圍是 PoolPrice、executor 的 `onExit`、WingmanReactive 的觸發、E 和重試、止損視窗、owner 函式；165 個測試在獨立的輸出資料夾
重跑通過。沒有部署前一定要改的合約問題。四個只需要改文件的點，決定如下：
1. 「視窗不會變短」不成立（Lasna 處理延遲不均時也可能變短）→ 已知限制改寫
2. 每個視窗在同一筆交易裡打一根高點，可以一直擋住止損 → 寫進已知限制，不改合約（取最高價的代價）
3. 同一筆交易的 Sync 比 Transfer 先處理時，E 會把 leader 的賣單算兩次 → 補進順序那條已知限制
4. 止損被擋期間、價格又回到 E 以上時，跟賣重試要晚一筆 Sync（那筆先送了止損）→ 只是延遲，不改

## 實測結果（2026-12-05 測試網，最終部署）

README 和影片只用這一組地址和交易；12/4 的兩次部署只留在 leader 出場的設計文件。

**合約**

| 合約 | 鏈 | 地址 | 部署交易 |
|---|---|---|---|
| WingmanReactive | Lasna | 0x90e3149934d36858fc3d186276c35bea0d24891e | 0x9cf4b1f4acc96160c7c66a989673c04fee1b15d9f65e89afd4fc6db282038291 |
| WingmanExecutor | Base Sepolia | 0xf093459EC4ebe17F301D44C184FC6687dfF9490A | 0x00d2602ab4ecbdd94b8fe54c77e2a14e71134d00775b8115bc5f2503453f64de |
| setExecutor | Lasna | — | 0x1757b7b1853ba49de49b9a06a37036cbcd6a594a2793f29ba50b7a179c232f46 |
| V2Factory、Launchpad、V2Router | Base Sepolia | 沿用 12/4：0x09d3791041D69C88Ad827A493181a1Dc90bc2954、0x728deEddA83cb6929cdF96908e9cBc8DbdeF8740、0xA422bB945F19E74d0dAE964F415d587ccF2a256F | 見 leader 出場的設計文件 |
| WDEMO、池子（止盈那一輪） | Base Sepolia | 0x063996cC2718C1FDf3522856668621eC05a1075f、0x1e69657dA5C9B3D0670eB05a889D53df9f343351 | 0x8b42ca9815bee6cd35987d904de594030dad46580a5b2c629fb76b52f6d88afd |
| WDEMO、池子（跟賣那一輪） | Base Sepolia | 0x49b381C691051DF7Ef7EFeB55133C84d08e3F4D9、0xdb7978e7C108A794c78755eDe65119e68F79a575 | 0x783728983181eb94a3f2f179fde2917578f5dff3ec08345d39d3b4848ee84e88 |

03 另外三筆：注資 0x8a9fab2e35f203029dc6358cb0def65c003582c74940c4b3a423ca459bc5b6d1、包 WETH
0xa36aa57daec314f7d48ac2c5b117ea8c0f5872a7d1f81e20a6796e6553bd8539、授權 0x9b6c403fe81782dfab668a339e10bab2d62c8716a6a88e4f06229a6403947b9b。

**跟買：leader 買進 → Reactive → 回調**（止盈那一輪）

| 跳 | 鏈、區塊 | 時間 | 交易 |
|---|---|---|---|
| leader 用 0.000025 ETH 買 WDEMO | Base Sepolia 67649214 | 06:21:51 UTC | [0x8ac6d9a8b2f0baac74e4f31200509f85d15ecad2b49239880c3baa999ee872bc](https://sepolia.basescan.org/tx/0x8ac6d9a8b2f0baac74e4f31200509f85d15ecad2b49239880c3baa999ee872bc) |
| WingmanReactive 的 react()，請求 onLeaderSwap | Lasna 9992554 | 同一秒 | [0x8a2100e4ad2b760a697746f48a764b81ef91936903e4bb649c11879cca6eab16](https://lasna.reactscan.net/tx/0x8a2100e4ad2b760a697746f48a764b81ef91936903e4bb649c11879cca6eab16) |
| 回調：跟買 0.00002 WETH，Bought | Base Sepolia 67649220 | +1 秒 | [0x2068cfa4c24e543483a497479ea1ceb48fdb73cc69b5479898189236357517b5](https://sepolia.basescan.org/tx/0x2068cfa4c24e543483a497479ea1ceb48fdb73cc69b5479898189236357517b5) |

**止盈：market 拉盤 → Reactive（Sync 碰到止盈線）→ 回調**

| 跳 | 鏈、區塊 | 時間 | 交易 |
|---|---|---|---|
| market 用 0.0003 ETH 買 WDEMO（08） | Base Sepolia 67650329 | 06:25:34 UTC | [0x7cfb350a47baebd30db3f21edc5d06d9b4923f34fec73ad5a0cb9e5da9a91af9](https://sepolia.basescan.org/tx/0x7cfb350a47baebd30db3f21edc5d06d9b4923f34fec73ad5a0cb9e5da9a91af9) |
| WingmanReactive 的 react()（那筆的 Sync，logIndex 6），請求 onExit、kind = TakeProfit | Lasna 9992761 | +0 秒 | [0xc5d87494e3dbbad56788698354ef267849f5649877fc7e1256976833e0d38b0a](https://lasna.reactscan.net/tx/0xc5d87494e3dbbad56788698354ef267849f5649877fc7e1256976833e0d38b0a) |
| 回調：賣出整個倉位，Exited | Base Sepolia 67650334 | +1 秒 | [0x1b08b916f1c13dc580a0fb92e33293a09a10748afb961fc2627781b97aaa030c](https://sepolia.basescan.org/tx/0x1b08b916f1c13dc580a0fb92e33293a09a10748afb961fc2627781b97aaa030c) |

拉盤前 `--status` 顯示「take profit +47.6% away, stop loss -31.1% away」。整個倉位（18,618,372,422,508,971,913,787,902）賣得
0.000032736539829326 WETH：跟買付 0.00002，**賺 63.7%**，和 `test_demoNumbers_pumpCrossesTheTakeProfit` 算的數字完全一樣。
follower 的 WETH 0.000758919611250232 → 0.000791656151079558。

**跟賣：leader 賣出 → Reactive → 回調**（第二輪：05 發新幣、06 跟買成交後）

| 跳 | 鏈、區塊 | 時間 | 交易 |
|---|---|---|---|
| leader 買進（06），跟買 Bought | Base Sepolia 67653512 → 67653516 | 06:36:11 UTC，+1 秒 | [0x683c4faeb6837dabc302887d22c463964e04c7518fb003f449be8bfa5713dcb8](https://sepolia.basescan.org/tx/0x683c4faeb6837dabc302887d22c463964e04c7518fb003f449be8bfa5713dcb8) → Lasna [0x3d461f87…](https://lasna.reactscan.net/tx/0x3d461f870b6b66f1cccfa360050b54fcd5f24205d7df8a28bbb937a033037e16) → [0xf053ce84…](https://sepolia.basescan.org/tx/0xf053ce84b190f66bdae9d4d42d610e094b66ef509b8a696ed6e5a09b5ba2786c) |
| leader 賣光 WDEMO（07；前一筆是 approve 0xedd34137259ffe8a834dcb276b977a8f74c4ee9fcae1ff3b331ca319cf7132f6） | Base Sepolia 67658957 | 06:54:20 UTC | [0x7c83982f08c5900227c2cbae5b24635ce6cacad3b696feac6748679c4439ec48](https://sepolia.basescan.org/tx/0x7c83982f08c5900227c2cbae5b24635ce6cacad3b696feac6748679c4439ec48) |
| WingmanReactive 的 react()（leader 的 Transfer，logIndex 9），請求 onExit、kind = LeaderExit | Lasna 9994362 | 同一秒 | [0x92990fa23d21738eb5c934a1e794e94a990991e68355d5ea258befab597652c0](https://lasna.reactscan.net/tx/0x92990fa23d21738eb5c934a1e794e94a990991e68355d5ea258befab597652c0) |
| 回調：賣出整個倉位，Exited | Base Sepolia 67658963 | +1 秒 | [0x4430521478a161f9d79d4c92bc1cb840d12dc4e86dfa130fee7d8552f7fb892d](https://sepolia.basescan.org/tx/0x4430521478a161f9d79d4c92bc1cb840d12dc4e86dfa130fee7d8552f7fb892d) |

payload 的基準是 E（WETH 0.001019104670138714、代幣 9.81e26，leader 這筆賣完後的估算）。整個倉位賣得 0.000018919611250232 WETH，
這一趟虧 5.4%（淺池子來回的手續費和價差，和 12/4 一樣）。之後 `--status` 顯示倉位已清空。

**實收費用**

| | 實收 |
|---|---|
| 跟買回調（executor，區塊 67649220、67653516） | 0.0000023272788、0.0000020827224 ETH |
| 止盈回調（executor，區塊 67650334） | 0.000001226703368093 ETH |
| 跟賣回調（executor，區塊 67658963） | 0.0000012456048 ETH |
| WingmanReactive（setExecutor 的訂閱、兩輪的所有 react()） | 1 → 0.8522272 lREACT，共 0.1477728 |

預演量到的回調 gas（鏈上真實狀態）：跟買 296,127 和 259,073、止盈 128,901、跟賣 131,787。

**部署時的插曲**：第一次跑 03 時 `.env` 的 REACTIVE 還是舊地址，部署出的 executor 0x92259a321ebe08d2b47675585f3c4165de0e5973
只認舊的 WingmanReactive，不能用（舊的已提光 lREACT，也只回調舊 executor，所以它不會被觸發）。04 因為對舊合約呼叫 setExecutor，
模擬就失敗，沒有送出。改好 `.env` 後重跑 03、04；那個 executor 的 0.0001 ETH 已用 withdrawEth 領回、WETH 授權已歸零。
舊部署（12/4 第二次）也已收尾：WETH 授權歸零、executor 的 ETH 和 WingmanReactive 的 lREACT 都領回。

**還沒做**：在 Basescan 驗證原始碼（`.env` 還沒有 ETHERSCAN_API_KEY），照計畫放到 README 之後補。
