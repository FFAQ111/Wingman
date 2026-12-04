# Reactive 訂閱 Swap Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** WingmanReactive 在 Lasna 訂閱 leader 在 Base Sepolia 收到的 V2 Swap，篩掉不可能是買單的事件，請求回調到 WingmanExecutor 的 `onLeaderSwap`；owner 設一次 executor、提領 lREACT，任何人都能替它補欠費。

**Architecture:** `WingmanReactive` 繼承 reactive-lib-omni 的 `AbstractReactive`：建構子訂閱，`react()` 拆出 `LeaderSwap`，用 `SYSTEM.requestCallbackV_1_0` 請求回調；跨鏈的結構、函式都來自 `IWingmanExecutor`。單元測試跑在 reactive-test-lib@omni 上（真的 Omni 系統合約和 callback proxy）：`SwapEmitter` 假扮池子發 Swap，`RecordingExecutor` 記下收到的回調。test-lib 做不到的情況（非 0 的 txHash、亂填的 data、量 gas）改成以系統合約的身分直接呼叫 `react()`。

**Tech Stack:** Solidity 0.8.29（cancun、via_ir）、Foundry、forge-std v1.15.0、reactive-lib-omni v0.1.0、system-smart-contracts（omni）、reactive-test-lib@omni

**Spec:** `docs/superpowers/specs/2026-12-04-reactive-swap-design.md`

## Global Constraints

- `pragma solidity 0.8.29;`；import 寫成 `import { X } from "...";`；每次 commit 前跑 `forge fmt`；`forge lint` 維持沒有輸出（關掉某條 lint 時用 `// forge-lint: disable-next-line(<rule>)` 並寫明為什麼安全，同 WingmanExecutor）
- 程式碼、註解、commit 訊息用英文；commit 訊息最後一行 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`
- immutable、constant 用 SCREAMING_SNAKE_CASE
- 只用 Omni API：`AbstractReactive`、`SYSTEM.subscribe`、`SYSTEM.requestCallbackV_1_0`；不用 vmOnly、rnOnly、`emit Callback`、0x…fffFfF、ReactVM
- `react()` 掛 `onlySystem`；條件不符一律 return，不 revert；不發自己的事件（系統合約的 `CallbackRequest` 已帶著 payload）
- payload 用 `abi.encodeCall(IWingmanExecutor.onLeaderSwap, (address(0), swap))`，訂閱用 `IUniswapV2Pair.Swap.selector`；不改 `IWingmanExecutor`
- lREACT 只能付給 OWNER（`withdraw`）或系統合約（AbstractPayer 的 `pay`、`coverDebt`）
- src 不 import `script/`：`TRADING_CHAIN_ID`、`LEADER` 走建構子參數
- 測試不能呼叫 `vm.recordLogs`、`vm.getRecordedLogs`（test-lib 自己掌控）；發事件的合約和回調收件者都要 `_registerContract`，沒註冊的會被默默丟掉

## 寫計畫時多做的決定（spec 已同步）

- `error ZeroAddress()`：建構子的 `leader`、`setExecutor` 的參數拒絕 `address(0)`。forge lint 的 missing-zero-check 會報這兩處；零 leader 等於誰都不跟，executor 設成零又不算設過
- `react()` 解 data 之前先確認 `log.data.length == 128`：任何人都能發 topic0 是 Swap、收款人是 leader、data 亂填的事件，直接 `abi.decode` 會 revert
- `leader` 照 spec 從 topic2 取，加 `// forge-lint: disable-next-line(unsafe-typecast)`，註明訂閱只比對 leader 的位址
- 已用 scratchpad 的原型確認：這份計畫的 14 個測試對原型全部通過；拿掉 Task 2 的篩選時，Task 1 的 9 個照樣通過、Task 2 的 3 個照 Task 2 Step 2 的方式失敗。`vm.expectCall` 抓得到建構子裡的 subscribe，`expectCall(..., 0)` 配 selector 前綴能斷言「沒呼叫」；直接呼叫一次 `react()` 約 51,200 gas

## Review Focus

1. 任何池子、任一方向的 leader 買單都要回調（訂閱的 contract 是 `address(0)`）；只認一個池子或一個方向的話，demo 會過、主網會漏單 → Task 1 `test_constructor_subscribesToLeaderSwapsOnAnyPool`、`test_leaderBuysOnAnyPool_inEitherDirection`
2. 鏈上 LogRecord 的 txHash、logIndex 不是 0，test-lib 卻永遠給 0：欄位接錯在 test-lib 裡看不出來，trace 會串不起來 → Task 1 `test_react_copiesOriginTxHashAndLogIndex`
3. 任何人都能發 topic0 是 Swap、data 長度不對的假事件，`react()` 要 return、不能 revert → Task 2 `test_react_ignoresOtherEventsAndMalformedSwaps`
4. executor 還沒設時，test-lib 會默默丟掉送往 `address(0)` 的回調，只看 `_react` 的回傳會誤判通過；要數 `CallbackRequest` → Task 2 `test_noExecutorYet_requestsNothing`
5. lREACT 用完會欠費、訂閱被暫停（無聲停擺）；補錢後任何人呼叫 `coverDebt` 都要能清債、恢復反應 → Task 3 `test_coverDebt_clearsDebtAndReactingResumes`

---

### Task 1: WingmanReactive：訂閱、請求回調、setExecutor

**Files:**
- Create: `src/WingmanReactive.sol`, `test/WingmanReactive.t.sol`, `test/mocks/SwapEmitter.sol`, `test/mocks/RecordingExecutor.sol`

**Interfaces:**
- Consumes: `IWingmanExecutor`（`LeaderSwap`、`onLeaderSwap`）、`IUniswapV2Pair.Swap`；測試用 `Config.LASNA_CHAIN_ID`、`Config.BASE_SEPOLIA_CHAIN_ID`、`Config.SYSTEM_CONTRACT`
- Produces:
  - `contract WingmanReactive is AbstractReactive`：成員逐字照 spec 的「介面」一節，另加 `error ZeroAddress();`。`react()` 在這個 task 只做 spec 第 4、5 步，第 1–3 步是 Task 2
  - `contract SwapEmitter { function emitSwap(uint256 amount0In, uint256 amount1In, uint256 amount0Out, uint256 amount1Out, address to) external; }`：`emit IUniswapV2Pair.Swap(msg.sender, amount0In, amount1In, amount0Out, amount1Out, to)`
  - `contract RecordingExecutor is IWingmanExecutor`：`uint256 public calls`、`address public lastSender`、`function lastSwap() external view returns (LeaderSwap memory)`；`onLeaderSwap` 把 `calls` 加一、記下 `callbackSender` 和 `swap`。不設權限：它只是記錄器，真 executor 的兩道檢查在 WingmanExecutor.t.sol 測過
  - 測試輔助函式（之後的 task 共用）：`_deployReactive(address leader_) returns (WingmanReactive)`、`_swap(SwapEmitter pool_, uint256 amount0In, uint256 amount1In, uint256 amount0Out, uint256 amount1Out, address to)`、`_record(address pool_, uint256 amount0In, uint256 amount1In, uint256 amount0Out, uint256 amount1Out, address to) returns (IReactive.LogRecord memory)`、`_callbackRequests() returns (uint256)`

- [ ] **Step 1: 寫兩個 mock、測試骨架和會失敗的測試**

兩個 mock 照上面的 Interfaces，各一個檔案。

骨架（`test/WingmanReactive.t.sol`，`contract WingmanReactiveTest is ReactiveTest`）：
- test-lib 的 import：`import { CallbackResult, FeeMode, ReactiveTest } from "reactive-test-lib/ReactiveTest.sol";`、`import { OmniConstants } from "reactive-test-lib/OmniConstants.sol";`；介面從 `@reactive/src/interfaces/`（`IReactive`、`ISubscriptionService`、`ISystemContract`，Task 3 加 `IPayable`），`AbstractPayer` 從 `@reactive/src/base/`
- 常數：`IN = 0.00005 ether`、`OUT = 1_000e18`（Reactive 不知道哪邊是 WETH，用兩個中性的量）
- 角色：`follower`、`leader` 用 `makeAddr`；狀態：`SwapEmitter pool`、`SwapEmitter otherPool`、`RecordingExecutor executor`、`WingmanReactive reactive`
- `setUp()`：`_reactiveSetUp(Config.LASNA_CHAIN_ID)`、`_registerChain(Config.BASE_SEPOLIA_CHAIN_ID)`；切到 Base Sepolia 部署 `pool`、`otherPool`、`executor`，三個都 `_registerContract` 到 Base Sepolia；切回 Lasna，`reactive = _deployReactive(leader)`，以 follower 身分 `setExecutor(address(executor))`
- `_deployReactive(leader_)`：以 follower 身分 `new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, leader_)`，再 `_registerContract(Config.LASNA_CHAIN_ID, …)`（沒註冊的 Reactive 合約，訂閱不算數）
- `_swap(...)`：切到 Base Sepolia、`pool_.emitSwap(...)`、切回 Lasna
- `_record(...)`：照 test-lib `ReactEngine._toLogRecord` 重建同一筆 Swap 的 LogRecord：`chainId: Config.BASE_SEPOLIA_CHAIN_ID, contractAddress: pool_, topic0: uint256(IUniswapV2Pair.Swap.selector), topic1: uint256(uint160(address(this)))`（SwapEmitter 用 msg.sender 當 sender）`, topic2: uint256(uint160(to)), topic3: 0, data: abi.encode(amount0In, amount1In, amount0Out, amount1Out), blockNumber: block.number, opCode: 3`（topic 數）`, blockHash: 0, txHash: 0, logIndex: 0`
- `_callbackRequests()`：`_countEmitted(Config.SYSTEM_CONTRACT, OmniConstants.TOPIC_CALLBACK_REQUEST)`，即上一次 `_react` 裡的回調請求數

```solidity
function test_constructor_subscribesToLeaderSwapsOnAnyPool() public {
    vm.expectCall(
        Config.SYSTEM_CONTRACT,
        abi.encodeCall(
            ISubscriptionService.subscribe,
            (
                Config.BASE_SEPOLIA_CHAIN_ID,
                address(0), // any pool
                uint256(IUniswapV2Pair.Swap.selector),
                OmniConstants.REACTIVE_IGNORE,
                uint256(uint160(leader)), // the Swap's recipient
                OmniConstants.REACTIVE_IGNORE
            )
        )
    );
    new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, leader);
}

function test_constructor_refusesZeroLeader() public {
    vm.expectRevert(WingmanReactive.ZeroAddress.selector);
    new WingmanReactive(Config.BASE_SEPOLIA_CHAIN_ID, address(0));
}

function test_leaderBuy_requestsCallbackToExecutor() public {
    _swap(pool, IN, 0, 0, OUT, leader);
    CallbackResult[] memory r = _react(FeeMode.Subsidized);

    assertEq(r.length, 1, "one callback");
    assertEq(r[0].destChainId, Config.BASE_SEPOLIA_CHAIN_ID);
    assertEq(r[0].recipient, address(executor));
    assertEq(r[0].gasLimit, 1_000_000);
    assertTrue(r[0].success, "the executor accepted it");
    assertEq(executor.calls(), 1);
    assertEq(executor.lastSender(), address(reactive), "the network fills in WingmanReactive's address");
    // test-lib's LogRecord has txHash, logIndex and blockHash 0 and the current block number.
    IWingmanExecutor.LeaderSwap memory expected = IWingmanExecutor.LeaderSwap({
        eventId: keccak256(abi.encode(_record(address(pool), IN, 0, 0, OUT, leader))),
        txHash: bytes32(0),
        logIndex: 0,
        pool: address(pool),
        leader: leader,
        amount0In: IN,
        amount1In: 0,
        amount0Out: 0,
        amount1Out: OUT
    });
    assertEq(abi.encode(executor.lastSwap()), abi.encode(expected), "delivered swap");
}

function test_leaderBuysOnAnyPool_inEitherDirection() public {
    _swap(pool, IN, 0, 0, OUT, leader); // token0 in, token1 out
    _swap(otherPool, 0, IN, OUT, 0, leader); // token1 in, token0 out, on another pool
    CallbackResult[] memory r = _react(FeeMode.Subsidized);
    assertEq(r.length, 2);
    assertEq(executor.calls(), 2);
    assertEq(executor.lastSwap().pool, address(otherPool));
    assertEq(executor.lastSwap().amount1In, IN);
}

function test_swapPayingSomeoneElse_isIgnored() public {
    _swap(pool, IN, 0, 0, OUT, makeAddr("someone else"));
    CallbackResult[] memory r = _react(FeeMode.Subsidized);
    assertEq(r.length, 0);
    assertEq(_callbackRequests(), 0);
}

function test_react_onlyFromSystemContract() public {
    IReactive.LogRecord memory log = _record(address(pool), IN, 0, 0, OUT, leader);
    address stranger = makeAddr("stranger");
    vm.prank(stranger);
    vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, stranger, Config.SYSTEM_CONTRACT));
    reactive.react(log);
}

/// On-chain LogRecords carry the origin txHash and logIndex, but test-lib always passes 0, so this test calls
/// react() directly with real-looking values.
function test_react_copiesOriginTxHashAndLogIndex() public {
    IReactive.LogRecord memory log = _record(address(pool), IN, 0, 0, OUT, leader);
    log.txHash = uint256(keccak256("origin tx"));
    log.logIndex = 7;
    log.blockHash = uint256(keccak256("origin block"));
    IWingmanExecutor.LeaderSwap memory expected = IWingmanExecutor.LeaderSwap({
        eventId: keccak256(abi.encode(log)),
        txHash: keccak256("origin tx"),
        logIndex: 7,
        pool: address(pool),
        leader: leader,
        amount0In: IN,
        amount1In: 0,
        amount0Out: 0,
        amount1Out: OUT
    });
    vm.expectCall(
        Config.SYSTEM_CONTRACT,
        abi.encodeCall(
            ISystemContract.requestCallbackV_1_0,
            (ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: Config.BASE_SEPOLIA_CHAIN_ID,
                    recipient: address(executor),
                    gasLimit: 1_000_000,
                    payload: abi.encodeCall(IWingmanExecutor.onLeaderSwap, (address(0), expected))
                }))
        )
    );
    vm.prank(Config.SYSTEM_CONTRACT);
    reactive.react(log);
}

function test_react_gasStaysFarBelowTheCap() public {
    IReactive.LogRecord memory log = _record(address(pool), IN, 0, 0, OUT, leader);
    vm.prank(Config.SYSTEM_CONTRACT);
    uint256 gasBefore = gasleft();
    reactive.react(log);
    uint256 used = gasBefore - gasleft();
    console2.log("react() gas:", used);
    assertLt(used, 300_000, "react() gets at most 900,000 gas");
}

function test_setExecutor_onlyOwner_nonZero_onlyOnce() public {
    WingmanReactive fresh = _deployReactive(makeAddr("other leader"));
    address stranger = makeAddr("stranger");
    address another = makeAddr("another executor");

    vm.prank(stranger);
    vm.expectRevert(WingmanReactive.NotOwner.selector);
    fresh.setExecutor(address(executor));

    vm.prank(follower);
    vm.expectRevert(WingmanReactive.ZeroAddress.selector);
    fresh.setExecutor(address(0));

    vm.expectEmit(address(fresh));
    emit WingmanReactive.ExecutorSet(address(executor));
    vm.prank(follower);
    fresh.setExecutor(address(executor));
    assertEq(fresh.executor(), address(executor));

    vm.prank(follower);
    vm.expectRevert(WingmanReactive.ExecutorAlreadySet.selector);
    fresh.setExecutor(another);
}
```

- [ ] **Step 2: 跑測試確認失敗**

Run: `forge test --match-contract WingmanReactiveTest`
Expected: 編譯失敗（`WingmanReactive` 不存在）

- [ ] **Step 3: 實作 `src/WingmanReactive.sol`**

- 宣告、成員、建構子簽名逐字照 spec 的「介面」一節，另加 `error ZeroAddress();`。NatSpec：合約一段說明；`CALLBACK_GAS_LIMIT` 用一兩行寫 spec「收費和 gasLimit」的理由
- 建構子：`require(leader != address(0), ZeroAddress())`；`OWNER = msg.sender`；設好兩個 immutable；照 spec 的「訂閱」那行呼叫 `SYSTEM.subscribe`
- `react(LogRecord calldata log) external onlySystem`：spec 第 4、5 步。`abi.decode(log.data, (uint256, uint256, uint256, uint256))` 拆出四個 amount；`LeaderSwap` 的欄位逐一照 spec 第 4 步（`leader` 那行加 unsafe-typecast 的 lint 註解）；請求回調照第 5 步，`recipient` 是 `executor`
- `setExecutor(address executor_) external onlyOwner`：已經設過 → `ExecutorAlreadySet`；`executor_` 是零 → `ZeroAddress`；寫入後 `emit ExecutorSet(executor_)`
- `onlyOwner` 修飾符只呼叫 private 的 `_onlyOwner()`（`require(msg.sender == OWNER, NotOwner())`），同 WingmanExecutor

- [ ] **Step 4: 跑測試確認通過**

Run: `forge test --match-contract WingmanReactiveTest -vv`
Expected: 9 passed；log 印出的 `react() gas` 約 51,000（原型量到 51,157），超過 100,000 就停下來回報。`forge test` 全部通過（原本 50 個 + 9 = 59），`forge lint` 沒有輸出

- [ ] **Step 5: Commit**

```bash
git add src/WingmanReactive.sol test/WingmanReactive.t.sol test/mocks/SwapEmitter.sol test/mocks/RecordingExecutor.sol
git commit -m "feat: add WingmanReactive: subscribe to leader swaps and request the copy-buy callback"
```

---

### Task 2: 篩掉不可能是 leader 買單的事件

**Files:**
- Modify: `src/WingmanReactive.sol`, `test/WingmanReactive.t.sol`

**Interfaces:**
- Consumes: Task 1 的 `_deployReactive`、`_swap`、`_record`、`_callbackRequests`

- [ ] **Step 1: 寫會失敗的測試**

```solidity
function test_swapsThatCannotBeBuys_areIgnored() public {
    _swap(pool, 0, 0, 0, 0, leader); // nothing moved
    _swap(pool, IN, IN, 0, OUT, leader); // both sides paid in
    _swap(pool, IN, 0, OUT, OUT, leader); // both sides paid out
    _swap(pool, IN, 0, IN, 0, leader); // in and out on the same side
    _swap(pool, IN, 0, 0, 0, leader); // nothing paid out
    _swap(pool, 0, IN, OUT, 0, leader); // the one real buy, which shows react() ran for the batch
    _react(FeeMode.Subsidized);
    assertEq(_callbackRequests(), 1, "only the real buy");
    assertEq(executor.lastSwap().amount1In, IN, "and it is that buy");
}

/// test-lib silently drops callbacks to unregistered recipients such as address(0), so this counts requests.
function test_noExecutorYet_requestsNothing() public {
    address otherLeader = makeAddr("other leader");
    WingmanReactive fresh = _deployReactive(otherLeader);
    _swap(pool, IN, 0, 0, OUT, otherLeader);
    _react(FeeMode.Subsidized);
    assertEq(_callbackRequests(), 0, "no request before the executor is set");

    vm.prank(follower);
    fresh.setExecutor(address(executor));
    _swap(pool, IN, 0, 0, OUT, otherLeader);
    _react(FeeMode.Subsidized);
    assertEq(_callbackRequests(), 1, "the same swap is followed once it is set");
}

/// Anyone can emit a log with Swap's topic0 and the leader as topic2, whatever the data; react() returns.
function test_react_ignoresOtherEventsAndMalformedSwaps() public {
    IReactive.LogRecord memory sync = _record(address(pool), IN, 0, 0, OUT, leader);
    sync.topic0 = uint256(IUniswapV2Pair.Sync.selector); // a buy's data under another event
    IReactive.LogRecord memory noData = _record(address(pool), IN, 0, 0, OUT, leader);
    noData.data = "";
    IReactive.LogRecord memory threeWords = _record(address(pool), IN, 0, 0, OUT, leader);
    threeWords.data = new bytes(96);

    vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
    vm.startPrank(Config.SYSTEM_CONTRACT);
    reactive.react(sync);
    reactive.react(noData);
    reactive.react(threeWords);
    vm.stopPrank();
}
```

- [ ] **Step 2: 跑測試確認失敗**

Run: `forge test --match-contract WingmanReactiveTest`
Expected: 形狀測試數到 6 個請求（`6 != 1`）；executor 未設的測試數到 1 個（送往 `address(0)`）；`react(noData)` 因為 decode 失敗而 revert

- [ ] **Step 3: 實作 spec「react 流程」第 1–3 步**

依序，任何一步不過就 return，都放在 Task 1 的拆欄位之前：
1. `log.topic0 != uint256(IUniswapV2Pair.Swap.selector)`
2. `executor == address(0)`（讀進區域變數一次，之後當 `recipient` 用）
3. `log.data.length != 128`；decode 後只有 `amount0In > 0 && amount1Out > 0 && amount1In == 0 && amount0Out == 0`，或 `amount1In > 0 && amount0Out > 0 && amount0In == 0 && amount1Out == 0` 才往下走

- [ ] **Step 4: 跑測試確認通過**

Run: `forge test --match-contract WingmanReactiveTest -vv`
Expected: 12 passed；`forge test` 全部通過（62 個），`forge lint` 沒有輸出

- [ ] **Step 5: Commit**

```bash
git add src/WingmanReactive.sol test/WingmanReactive.t.sol
git commit -m "feat: skip events that cannot be a leader buy before requesting a callback"
```

---

### Task 3: 費用管理（withdraw、coverDebt）和收尾

**Files:**
- Modify: `src/WingmanReactive.sol`, `test/WingmanReactive.t.sol`, `CLAUDE.md`

**Interfaces:**
- Produces: `function withdraw(uint256 amount) external`（onlyOwner，`_pay(payable(OWNER), amount)`）；`function coverDebt() external`（任何人都能呼叫，`_coverDebt()`）。NatSpec 比照 WingmanExecutor 的 `withdrawEth`、`coverDebt`，把 ETH 換成 lREACT、callback proxy 換成系統合約

- [ ] **Step 1: 寫會失敗的測試**

```solidity
function test_withdraw_onlyOwner_onlyToOwner() public {
    hoax(follower, 1 ether);
    WingmanReactive funded = new WingmanReactive{ value: 1 ether }(Config.BASE_SEPOLIA_CHAIN_ID, leader);
    assertEq(address(funded).balance, 1 ether, "funded at deployment");
    address stranger = makeAddr("stranger");

    vm.prank(stranger);
    vm.expectRevert(WingmanReactive.NotOwner.selector);
    funded.withdraw(1 ether);

    vm.prank(follower);
    funded.withdraw(0.4 ether);
    assertEq(follower.balance, 0.4 ether, "paid to the owner");
    assertEq(address(funded).balance, 0.6 ether);
}

/// Out of lREACT, WingmanReactive owes its react() fee and the network pauses its subscription. Once it holds
/// lREACT again, anyone can cover the debt and reacting resumes.
function test_coverDebt_clearsDebtAndReactingResumes() public {
    IPayable system = IPayable(payable(Config.SYSTEM_CONTRACT));
    vm.txGasPrice(1 gwei);
    _swap(pool, IN, 0, 0, OUT, leader);
    _react(FeeMode.Metered); // reactive holds no lREACT
    uint256 owed = system.debt(address(reactive));
    assertGt(owed, 0, "the react() fee became debt");

    _swap(pool, IN, 0, 0, OUT, leader);
    _react(FeeMode.Subsidized);
    assertEq(_callbackRequests(), 0, "paused while in debt");

    vm.deal(address(reactive), 1 ether);
    vm.prank(makeAddr("anyone"));
    reactive.coverDebt();
    assertEq(system.debt(address(reactive)), 0, "debt covered");
    assertEq(address(reactive).balance, 1 ether - owed, "paid from its own balance");

    _swap(pool, IN, 0, 0, OUT, leader);
    _react(FeeMode.Subsidized);
    assertEq(_callbackRequests(), 1, "reacting resumes");
}
```

- [ ] **Step 2: 跑測試確認失敗**

Run: `forge test --match-contract WingmanReactiveTest`
Expected: 編譯失敗（`withdraw`、`coverDebt` 不存在）

- [ ] **Step 3: 實作兩個函式，更新 CLAUDE.md**

- 照 Interfaces 加 `withdraw`、`coverDebt`
- CLAUDE.md：
  - 目錄地圖 `test/`：`WingmanExecutor.t.sol` 下面加一行 `WingmanReactive.t.sol    WingmanReactive 的單元測試（reactive-test-lib@omni，假池子發 Swap、假 executor 記錄回調）`；`mocks/` 那行補上「發 Swap 的假池子、記錄回調的假 executor」
  - 已知限制加一條：leader 直接收 WETH 的賣單也會通過 Reactive 的形狀篩選，到 executor 才判成 NotBuy，每次多付一筆回調費（要等 PairCreated 那一項才省得掉）
  - 地址與常數加一條：重新部署時，舊的 WingmanReactive 只要還有 lREACT 就會繼續回調舊 executor：先用 `withdraw` 提光它的 lREACT（讓它停擺），再撤銷舊 executor 的 WETH 授權
  - 進度：勾掉「Reactive 訂閱 Swap、請求回調」，拿掉後面的括號

- [ ] **Step 4: 全部驗證**

Run: `forge fmt && forge lint && forge test`
Expected: `forge lint` 沒有輸出；64 個測試全過（原本 50 + WingmanReactive 14）

- [ ] **Step 5: Commit，然後告訴使用者可以 /clear**

```bash
git add src/WingmanReactive.sol test/WingmanReactive.t.sol CLAUDE.md
git commit -m "feat: add WingmanReactive fee withdrawal and debt cover"
```
