# leader 出場 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** leader 把我們有倉位的幣轉出時，executor 把整個倉位賣回池子、WETH 直接回 owner；owner 能手動平倉；跨鏈介面定成最終版（含止盈止損的欄位）；測試網跑通買進和出場兩條流程。

**Architecture:** executor 開倉時發的 PositionOpened 帶跟買後的儲備量和止盈、止損價；任何方式平倉都發 PositionClosed。WingmanReactive 在 `setExecutor` 時訂閱這兩個事件：開倉就記下池子、用事件裡的儲備量當起始值、動態訂閱那個池子的 Sync 持續更新；平倉就取消訂閱、清掉狀態。建構子多訂閱「付款人是 leader 的任何 Transfer」：代幣有倉位、金額大於 0，才請求 `onExit`，payload 帶 Reactive 記的儲備量。executor 的 `onExit` 用那份儲備量算出基準量，扣掉 exitSlippageBps 當最少收到量；達到就把代幣轉進池子，WETH 由池子直接付給 owner。demo 的 router 多一個 `sell`：池子把 WETH 付給 router，router 換成 ETH 再轉給賣方。

**Tech Stack:** Solidity 0.8.29（cancun、via_ir）、Foundry（forge-std v1.15.0）、reactive-lib-omni v0.1.0、reactive-test-lib@omni、bash + cast + jq

**Spec:** `docs/superpowers/specs/2026-12-04-leader-exit-design.md`

**執行方式（使用者定的）：** Native。第 1～7 步連續做完、不停下來問；第 5 步完成時交出 Fable 的審查指示，審查和第 6、7 步同時進行；第 9 步的廣播由使用者執行。

## Global Constraints

- `pragma solidity 0.8.29;`；import 寫成 `import { X } from "...";`；每次 commit 前跑 `forge fmt`；`forge lint` 維持沒有輸出（關掉某條 lint 時用 `// forge-lint: disable-next-line(<rule>)` 並寫明為什麼安全）
- 程式碼、註解、commit 訊息用英文；commit 訊息最後一行 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`
- immutable、constant 用 SCREAMING_SNAKE_CASE
- 跨鏈介面只定義在 `IWingmanExecutor`；payload 用 `abi.encodeCall`，訂閱用事件的 `.selector`（Transfer 用 forge-std `IERC20.Transfer.selector`）。這一項結束後事件和 struct 不再改；`Status`、`ExitKind` 只往後加
- 只用 Omni API；`react()` 掛 `onlySystem`；`react()` 和回調條件不符一律 return、不 revert（`closePosition` 是 owner 自己的交易，可以 revert）
- 錢只能去 owner：出售所得由池子直接付給 OWNER，executor 不經手 WETH；手續費只付給 callback proxy／系統合約
- 繼承 ReactiveTest 的測試不能呼叫 `vm.recordLogs`、`vm.getRecordedLogs`；發事件的合約（包括測試中途才發的幣）都要 `_registerContract`
- 我不跑 `--broadcast`、`--account`、`cast send`；只跑 build、test、不廣播的 `forge script --sender <地址>`、唯讀的 cast
- 帳號地址：follower `0xc81F123eE42587FB5dCD00b6Fef3b8cC8303cdD8`、leader `0xEae4f66d262AC54eC39B7b406eed4Be7A264ECDe`、market `0x0FE907F319501Bb11c91A1711f6066b9c0Aea7bE`
- 開工前的基準：`forge test` 67 passed、2 skipped

## 寫計畫時多做的決定（spec 已同步）

- spec 說的「共用的賣出函式」拆成兩個 private：`_quoteSale`（view：池子、WETH 在哪邊、照現在的儲備量能換多少）和 `_sell`（刪倉位、發 PositionClosed、轉幣進池子、swap 給 OWNER）。`onExit` 和 `closePosition` 只差在最少收到量從哪來、不達標時 return 狀態還是 revert
- setLimits 的上限 `MAX_TAKE_PROFIT_BPS = 1_000_000`（止盈價最多是均價的 101 倍），在這個上限內算價格不會溢位
- 新錯誤：`ExitSlippageTooHigh`、`StopLossTooHigh`、`TakeProfitOutOfRange`（setLimits）；`NothingToClose`、`BelowMinWethOut`（closePosition）；router 的 `BelowMinOut`、`NotWeth`、`EthTransferFailed`
- WingmanReactive 用「`reservesOf[pool]` 不是 0」判斷池子是否在追蹤中：起始值是跟買後的儲備量，V2 池子有過流動性後儲備量不會歸零
- 06 和 07 共用 `script/Rehearsal.sol`：狀態名稱、從 log 讀出 CallbackHandled 的狀態
- 07 給 router 無上限授權：router 只會從呼叫者自己身上拉幣，別人用不到這個授權。這樣 07 被錯的帳號執行時，賣單會跑到「付款人是不是 LEADER」的檢查，報出清楚的錯誤
- trace.sh 的提示改成「這筆交易既沒有 Swap 也沒有 Transfer」才印

## Review Focus

1. 第三方對 leader 做 0 元 `transferFrom`（地址投毒的手法）會發出付款人是 leader 的 Transfer，不能觸發出場 → Task 4 `test_transferThatMovesNothing_requestsNothing`、Task 5 `test_zeroTransferFromByAnyone_doesNotExit`
2. WETH 在池子的 token0 還是 token1：出場基準和 PositionOpened 的儲備量都照池子的順序，方向弄反時基準差好幾個數量級，出場會一律被擋 → Task 2 `test_buy_reportsReservesAfterTheBuy_withWethAsToken1`、Task 3 `test_exit_worksWithWethAsToken1`
3. 取消 Sync 訂閱的參數和訂閱時不同，訂閱就不會真的取消：池子每筆交易都繼續扣 lREACT，行為上卻看不出來 → Task 4 `test_positionOpened_tracksThePoolAndSubscribesToItsSync` 和 `test_positionClosed_unsubscribesWithTheSameArguments` 逐一比對參數
4. ExitSlippage 之後倉位和 owner 的 WETH 都不能動，之後新的事件仍要能出場 → Task 3 `test_exit_belowSlippage_keepsThePositionAndCanExitLater`
5. 取消訂閱生效前才送到的 Sync、同一個池子重新開倉：舊狀態不能復活，新倉位要照常追蹤 → Task 4 `test_positionClosed_unsubscribesWithTheSameArguments`、`test_reopenedPosition_isTrackedAgain`

---

### Task 1: demo 市場：router 的 sell 和 minOut、IWETH.withdraw

**Files:**
- Modify: `src/interfaces/IWETH.sol`、`src/demo/V2Router.sol`、`test/mocks/WETH.sol`、`test/DemoMarket.t.sol`
- Modify（`router.buy` 的呼叫者改成兩個參數）：`test/WingmanExecutor.t.sol`（`_leaderBuys`、`test_skips_whenPricePumpedPastDrift`）、`test/EndToEnd.t.sol`（`_leaderBuys`）、`script/06_LeaderBuy.s.sol`

**Interfaces:**
- Produces:
  - `IWETH`：`function withdraw(uint256 amount) external;`
  - `V2Router.buy(address token, uint256 minOut) external payable returns (uint256 amountOut)`：成交量低於 minOut → `revert BelowMinOut()`
  - `V2Router.sell(address token, uint256 minOut) external returns (uint256 amountOut)`：賣掉 `IERC20(token).balanceOf(msg.sender)`。依序 `transferFrom(msg.sender, pair, amountIn)`、`pair.swap(…, address(this), "")`、`weth.withdraw(amountOut)`、把 ETH 轉給 msg.sender（失敗 `EthTransferFailed()`）；成交量低於 minOut → `BelowMinOut()`。成交量公式同 buy（997/1000）
  - `V2Router.receive()`：只收 `weth` 轉來的 ETH，其他 `revert NotWeth()`
  - 測試用 `WETH`：`event Withdrawal(address indexed src, uint256 wad);`、`withdraw` 照 WETH9：燒掉餘額和 totalSupply、發 Withdrawal、`payable(msg.sender).transfer(amount)`（只給 2300 gas，和 Base Sepolia 的 WETH9 一樣；router 的 `receive()` 太耗 gas 時測試會失敗）

- [ ] **Step 1: 寫會失敗的測試**（`test/DemoMarket.t.sol` 的 V2Router 段落）

新增輔助函式 `_buyAs(address account, address token, uint256 eth) internal returns (uint256 bought)`：`hoax(account, eth)` 之後 `router.buy{ value: eth }(token, 0)`。

```solidity
function test_router_buyRevertsBelowMinOut() public {
    (address token,) = _launch(0.01 ether);
    uint256 quote = _v2AmountOut(0.001 ether, 0.01 ether, launchpad.SUPPLY());
    hoax(leader, 0.001 ether);
    vm.expectRevert(V2Router.BelowMinOut.selector);
    router.buy{ value: 0.001 ether }(token, quote + 1);
    vm.prank(leader);
    assertEq(router.buy{ value: 0.001 ether }(token, quote), quote);
}

/// @dev Which side of a pair WETH is on depends on the addresses; on Base Sepolia both cases happen.
function test_router_sellWithWethAsToken0() public {
    _useWethAt(address(0x1000));
    (address token, address pair) = _launch(0.01 ether);
    assertEq(IUniswapV2Pair(pair).token0(), address(weth));
    uint256 bought = _buyAs(leader, token, 0.001 ether);
    (uint256 tokenReserve, uint256 wethReserve) = _reserves(pair, token);
    uint256 expected = _v2AmountOut(bought, tokenReserve, wethReserve);

    vm.startPrank(leader);
    IERC20(token).approve(address(router), bought);
    assertEq(router.sell(token, expected), expected);
    vm.stopPrank();

    assertEq(IERC20(token).balanceOf(leader), 0, "sells the whole balance");
    assertEq(leader.balance, expected, "paid in ETH");
    assertEq(weth.balanceOf(address(router)), 0);
    assertEq(address(router).balance, 0);
}
```
- `test_router_sellWithWethAsToken1`：同上，`_useWethAt(address(type(uint160).max))`，斷言 `token1() == address(weth)`
- `test_router_sellRevertsBelowMinOut`：同上的設定，`router.sell(token, expected + 1)` → `BelowMinOut`
- `test_router_sellEmitsSellerTransferAndPaysTheRouter`：`vm.expectEmit(token)` + `emit IERC20.Transfer(leader, pair, bought)`，再 `vm.expectEmit(pair)` + 收款人是 router 的 Swap（WETH 在哪邊照 `test_router_buyNamesBuyerAsSwapRecipient` 的寫法：`Swap(address(router), bought, 0, 0, out, address(router))` 或 `Swap(address(router), 0, bought, out, 0, address(router))`），然後 leader 賣出。NatSpec：賣方的 Transfer 是 WingmanReactive 要跟的；池子付給 router，所以沒有收款人是賣方的 Swap（那在 WingmanReactive 看來像一筆買單）
- `test_router_acceptsEthOnlyFromWeth`：`vm.deal(alice, 1 ether)`，以 alice 身分 `address(router).call{ value: 1 }("")`，`assertFalse(ok)`
- `test_weth_withdrawBurnsAndSendsEth`：alice deposit 1 ether；`vm.expectEmit(address(weth))` + `emit WETH.Withdrawal(alice, 0.4 ether)`；withdraw 0.4 ether；`weth.balanceOf(alice) == 0.6 ether`、`weth.totalSupply() == 0.6 ether`、`alice.balance == 0.4 ether`

- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract DemoMarketTest`
  Expected: 編譯失敗（buy 只收一個參數、沒有 sell、沒有 withdraw）
- [ ] **Step 3: 實作** IWETH、V2Router、測試用 WETH。V2Router 的 NatSpec 改寫：它讓 leader 用原生 ETH 買、賣，有 minOut
- [ ] **Step 4: 改 `router.buy` 的四個呼叫者，minOut 傳 0**。06 的註解寫明：demo 的 leader 在測試網不需要防夾，minOut 的行為由 DemoMarket 測試涵蓋
- [ ] **Step 5: 跑全部測試**
  Run: `forge test`
  Expected: 74 passed、2 skipped
- [ ] **Step 6: fmt、lint、commit** `feat: let the demo leader sell through the router with a minimum output`

### Task 2: 最終版介面型別、開倉帶出儲備量和止盈止損價

**Files:**
- Modify: `src/interfaces/IWingmanExecutor.sol`、`src/WingmanExecutor.sol`、`script/DemoConfig.sol`、`script/03_DeployExecutor.s.sol`、`script/05_Launch.s.sol`（註解）、`test/WingmanExecutor.t.sol`、`test/EndToEnd.t.sol`、`test/DeployScripts.t.sol`（`positionOf` 改成回傳三個值）

**Interfaces:**
- Consumes: Task 1 的 `router.buy(token, minOut)`
- Produces:
  - `IWingmanExecutor`：`ExitKind`、`Exit`、Status 新增的三個值、新的 `PositionOpened`、`PositionClosed`，逐字照 spec「介面（最終版）」（`onExit` 留到 Task 3）
  - `WingmanExecutor.Limits`：原本五個欄位之後加 `uint256 exitSlippageBps; uint256 takeProfitBps; uint256 stopLossBps;`
  - `struct Position { uint256 tokens; uint256 takeProfitPrice; uint256 stopLossPrice; }`、`mapping(address token => Position) public positionOf;`（getter 回傳 `(uint256 tokens, uint256 takeProfitPrice, uint256 stopLossPrice)`）
  - `uint256 public constant MAX_TAKE_PROFIT_BPS = 1_000_000;`、`uint256 private constant Q112 = 2 ** 112;`
  - `error ExitSlippageTooHigh(); error StopLossTooHigh(); error TakeProfitOutOfRange();`
  - `function _amountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) private view returns (uint256)`：V2 公式扣 FEE_BPS（就是 `_copyBuy` 現在那一行），Task 3 共用
  - DemoConfig：`EXIT_SLIPPAGE_BPS = 2000`（Task 3 的 4 倍情境測試會釘住它）、`TAKE_PROFIT_BPS = 5000`、`STOP_LOSS_BPS = 3000`（暫定，止盈止損那一項依 demo 調整）
  - 測試輔助：`_held(address token) internal view returns (uint256)`（`positionOf` 的 tokens）、`_findLog(Vm.Log[] memory logs, address emitter, bytes32 topic0) internal pure returns (Vm.Log memory)`（找不到就 revert；`_deliver` 改用它找 CallbackHandled）

- [ ] **Step 1: 改測試、寫會失敗的測試**（`test/WingmanExecutor.t.sol`）

`_testLimits()` 加 `exitSlippageBps: 2000, takeProfitBps: 5000, stopLossBps: 3000`；`_demoLimits()` 加 DemoConfig 的三個新常數；原本讀 `executor.positionOf(token)` 的地方改用 `_held(token)`；`test_setLimits_onlyOwner` 改成 `(,,,, uint256 maxPositions,,,) = executor.limits();`。

`test_buy_copiesLeaderAtPoolPrice`（這個測試 WETH 是 token0）：拿掉 PositionOpened 的 `vm.expectEmit`，CallbackHandled 的留著；
呼叫前加 `vm.recordLogs()`，呼叫後比對整筆 data。用 `abi.encode` 比對、不寫 `uint112(...)`：測試檔也跑 lint，往小轉型會報 unsafe-typecast。
```solidity
uint256 cost = 0.005 ether * 2 ** 112 / expectedOut; // our average price as UQ112x112
Vm.Log memory opened = _findLog(vm.getRecordedLogs(), address(executor), IWingmanExecutor.PositionOpened.selector);
assertEq(opened.topics[1], bytes32(uint256(uint160(token))));
assertEq(opened.topics[2], bytes32(uint256(uint160(pool))));
assertEq(
    opened.data,
    abi.encode(
        0.005 ether,
        expectedOut,
        wethReserve + 0.005 ether, // reserve0: the WETH side after our buy
        tokenReserve - expectedOut,
        cost * 15_000 / 10_000, // take profit +50%
        cost * 7000 / 10_000 // stop loss -30%
    )
);
(uint256 tokens, uint256 takeProfitPrice, uint256 stopLossPrice) = executor.positionOf(token);
assertEq(tokens, expectedOut);
assertEq(takeProfitPrice, cost * 15_000 / 10_000);
assertEq(stopLossPrice, cost * 7000 / 10_000);
```

新測試：
```solidity
/// @dev PositionOpened reports the pool's own reserves after the buy, in the pool's order: WingmanReactive's first
///      exit benchmark. WETH is token1 here, so reserve1 is the WETH side.
function test_buy_reportsReservesAfterTheBuy_withWethAsToken1() public {
    _useWethAt(address(type(uint160).max));
    (address token, address pool) = _launch(POOL_ETH);
    IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
    vm.recordLogs();
    vm.prank(address(proxy));
    executor.onLeaderSwap(reactive, swap);
    Vm.Log memory opened =
        _findLog(vm.getRecordedLogs(), address(executor), IWingmanExecutor.PositionOpened.selector);
    (,, uint112 reported0, uint112 reported1,,) =
        abi.decode(opened.data, (uint256, uint256, uint112, uint112, uint256, uint256));
    (uint112 reserve0, uint112 reserve1,) = IUniswapV2Pair(pool).getReserves();
    assertEq(reported0, reserve0, "token side");
    assertEq(reported1, reserve1, "WETH side");
}

/// @dev The largest take profit and a 100% stop loss still price a position.
function test_buy_atTheLimitsExtremes_stillPricesThePosition() public {
    WingmanExecutor.Limits memory limits = _testLimits();
    limits.takeProfitBps = executor.MAX_TAKE_PROFIT_BPS();
    limits.stopLossBps = 10_000;
    _setLimits(limits);
    (address token,) = _launch(POOL_ETH);
    _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
    (, uint256 takeProfitPrice, uint256 stopLossPrice) = executor.positionOf(token);
    assertGt(takeProfitPrice, 0);
    assertEq(stopLossPrice, 0, "a 100% stop loss is a price of zero");
}
```
- `test_setLimits_rejectsExitSlippageAbove100Percent`：10_001 → `ExitSlippageTooHigh`；10_000 可以（照 `test_setLimits_rejectsDriftAbove100Percent` 的寫法）
- `test_setLimits_rejectsStopLossAbove100Percent`：10_001 → `StopLossTooHigh`；10_000 可以
- `test_setLimits_rejectsTakeProfitOutOfRange`：先把 `executor.MAX_TAKE_PROFIT_BPS()` 讀進區域變數（引數裡的呼叫會用掉 prank）；0、上限 + 1 → `TakeProfitOutOfRange`；上限可以

- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract WingmanExecutorTest`
  Expected: 編譯失敗（Limits 沒有新欄位、positionOf 回傳一個值、PositionOpened 參數不對）
- [ ] **Step 3: 改 `IWingmanExecutor`**：照 spec，每個新型別、事件寫 NatSpec（儲備量照池子的順序、同 Sync；價格是 UQ112x112 的 WETH／代幣最小單位；PositionClosed 任何方式平倉都發）
- [ ] **Step 4: 改 `WingmanExecutor`**
  - `_setLimits`：原本的檢查之後，`exitSlippageBps <= BPS`、`stopLossBps <= BPS`、`0 < takeProfitBps <= MAX_TAKE_PROFIT_BPS`
  - `_copyBuy`：Holding 檢查改看 `positionOf[token].tokens`；成交量改用 `_amountOut`；均價 `cost = amount * Q112 / out`，止盈價 `cost * (BPS + takeProfitBps) / BPS`、止損價 `cost * (BPS - stopLossBps) / BPS`，連同 `out` 存進 `positionOf[token]`（仍在任何轉帳之前）；`swap` 之後讀 `getReserves()`，再發 PositionOpened。事件移到外部呼叫之後要加 `reentrancy-events` 的 lint 註解，理由同 `onLeaderSwap`：池子和代幣都已對過工廠和發射平台
- [ ] **Step 5: 改 DemoConfig、03、05、其他測試**
  - DemoConfig：三個新常數，各一行理由；MAX_POSITIONS 的註解改成「leader 出場或 owner 平倉後倉位就關閉」；
    REACTIVE_FUNDING 的註解改成：一輪（leader 買、跟買、leader 賣、出場）WingmanReactive 約反應八次（Swap、PositionOpened、
    幾筆 Sync、Transfer、PositionClosed），約 0.1 lREACT，1 lREACT 約夠八輪；實際用量第 9 步量
  - 03：Limits 帶三個新欄位
  - 05：「positions do not close in this version」改成「還有倉位的幣會被 Holding 擋下，所以每次試跑發新幣」
  - EndToEnd、DeployScripts：`executor.positionOf(token)` 改成解構第一個值
- [ ] **Step 6: 跑全部測試**
  Run: `forge test`
  Expected: 79 passed、2 skipped
- [ ] **Step 7: fmt、lint、commit** `feat: report the reserves and exit prices of each opened position`

### Task 3: executor 出場：`onExit`、`closePosition`

**Files:**
- Modify: `src/interfaces/IWingmanExecutor.sol`（加 `onExit`）、`src/WingmanExecutor.sol`、`test/mocks/RecordingExecutor.sol`、`test/WingmanExecutor.t.sol`；可能改 `script/DemoConfig.sol`（Step 5）

**Interfaces:**
- Consumes: Task 2 的 `Exit`、`ExitKind`、`Status.Exited/NoPosition/ExitSlippage`、`PositionClosed`、`Position`、`_amountOut`、`Limits.exitSlippageBps`、`_held`、`_findLog`；Task 1 的 `router.sell`
- Produces:
  - `IWingmanExecutor.onExit(address callbackSender, Exit calldata exit) external`
  - `WingmanExecutor.onExit`：`onlyServiceProvider onlyCallbackSender(callbackSender)`，`emit CallbackHandled(exit.eventId, exit.txHash, exit.logIndex, _exit(exit))`
  - `WingmanExecutor.closePosition(address token, uint256 minWethOut) external onlyOwner`；`error NothingToClose(); error BelowMinWethOut();`
  - private `_quoteSale(address token, uint256 tokens) view returns (address pool, bool wethIs0, uint256 wethOut)`：`pool = FACTORY.getPair(token, address(WETH))`、`wethIs0 = address(WETH) < token`、照現在的儲備量用 `_amountOut` 算
  - private `_sell(address token, address pool, bool wethIs0, uint256 tokens, uint256 wethOut)`：`delete positionOf[token]`、`--openPositions`、發 `PositionClosed(token, pool, tokens, wethOut)`，再 `require(IERC20(token).transfer(pool, tokens), TransferFailed())`、`swap(…, OWNER, "")`
  - `RecordingExecutor`：`uint256 public exitCalls;`、`function lastExit() external view returns (Exit memory)`；`onExit` 記下 `lastSender`、`exitCalls` 加一、存下 exit（Task 4 用）
  - 測試輔助：`_exitAt(address token, address pool) internal returns (IWingmanExecutor.Exit memory)`（新的 nonce 當 eventId、txHash、logIndex，同 `_newSwap`；儲備量取池子現在的 `getReserves()`，也就是 WingmanReactive 這時記的值；kind = LeaderExit）、`_deliverExit(IWingmanExecutor.Exit memory) internal returns (IWingmanExecutor.Status)`（同 `_deliver`）、`_leaderSellsAll(address token) internal`（leader 給 router 無上限授權後 `router.sell(token, 0)`）

- [ ] **Step 1: 寫會失敗的測試**（`test/WingmanExecutor.t.sol` 新增「exit」和「manual close」段落）

```solidity
function test_exit_sellsWholePositionToOwner() public {
    _useWethAt(address(0x1000)); // WETH is token0
    (address token, address pool) = _launch(POOL_ETH);
    _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
    uint256 tokens = _held(token);
    (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
    uint256 expectedOut = _v2AmountOut(tokens, tokenReserve, wethReserve);
    uint256 followerWeth = weth.balanceOf(follower);
    IWingmanExecutor.Exit memory exit = _exitAt(token, pool);

    vm.expectEmit(address(executor));
    emit IWingmanExecutor.PositionClosed(token, pool, tokens, expectedOut);
    vm.expectEmit(address(executor));
    emit IWingmanExecutor.CallbackHandled(exit.eventId, exit.txHash, exit.logIndex, IWingmanExecutor.Status.Exited);
    vm.prank(address(proxy));
    executor.onExit(reactive, exit);

    assertEq(weth.balanceOf(follower), followerWeth + expectedOut, "the pool pays the owner");
    assertEq(IERC20(token).balanceOf(address(executor)), 0, "the whole position is sold");
    assertEq(weth.balanceOf(address(executor)), 0, "WETH never stays in the executor");
    assertEq(_held(token), 0);
    assertEq(executor.openPositions(), 0);
}

/// @dev The recorded reserves say the pool held twice the WETH: twice today's price, far more than exitSlippageBps
///      above it. Nothing is sold, and a later event can still exit.
function test_exit_belowSlippage_keepsThePositionAndCanExitLater() public {
    (address token, address pool) = _launch(POOL_ETH);
    _deliver(_leaderBuys(token, LEADER_BUY));
    uint256 tokens = _held(token);
    uint256 followerWeth = weth.balanceOf(follower);
    IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
    if (address(weth) < token) exit.reserve0 *= 2;
    else exit.reserve1 *= 2;

    _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.ExitSlippage);
    assertEq(_held(token), tokens, "the position stays");
    assertEq(executor.openPositions(), 1);
    assertEq(weth.balanceOf(follower), followerWeth, "nothing sold");

    _assertStatus(_deliverExit(_exitAt(token, pool)), IWingmanExecutor.Status.Exited);
}
```
- `test_exit_worksWithWethAsToken1`：`_useWethAt(address(type(uint160).max))`、買進、`_deliverExit(_exitAt(token, pool))` → Exited、follower 的 WETH 增加、`_held(token) == 0`
- `test_exit_sellsWhenOutEqualsTheMinimum`：exitSlippageBps 設 0、基準等於現在的儲備量（minOut 剛好等於 out）→ Exited
- `test_exit_withoutBenchmark_doesNotSell`：exit 的 reserve0、reserve1 都是 0（算出的基準量是 0，minOut 會變成 0）→ ExitSlippage，
  倉位和 follower 的 WETH 都不變。NatSpec：正常流程不會送出 0，但這是資金路徑，沒有基準就不賣
- `test_exit_withoutPosition_isNoPosition`：沒買過的幣 → NoPosition；買進、出場（Exited）後再送一個新的 exit → NoPosition
- `test_exit_sameEventIsHandledOnce`：同一個 exit 送兩次 → Exited、Duplicate
- `test_exit_onlyFromCallbackProxy`、`test_exit_onlyFromWingmanReactive`：照 `test_callback_onlyFromCallbackProxy`、`test_callback_onlyFromWingmanReactive`，改呼叫 `onExit`
- `test_exit_thenTheSameTokenCanBeBoughtAgain`：買進、出場，leader 再買一次同一個幣 → Bought（不是 Holding）
- `test_closePosition_onlyOwner_paysOnlyTheOwner`：陌生人 → `NotOwner`；follower 用 `minWethOut = expectedOut` → 發 `PositionClosed(token, pool, tokens, expectedOut)`、follower 的 WETH 增加 expectedOut、`_held(token) == 0`、`openPositions() == 0`
- `test_closePosition_revertsWithoutPositionOrBelowMinimum`：沒有倉位 → `NothingToClose`；有倉位、`minWethOut = expectedOut + 1` → `BelowMinWethOut`，倉位還在

demo 數字（spec「Demo 數字」）：
```solidity
/// @dev The demo's real numbers: the leader sells everything right after our copy, so our exit gets less than at
///      the reserves WingmanReactive recorded (those after our buy) by about the leader's own sell.
function test_demoNumbers_leaderExitIsFollowed() public {
    _setLimits(_demoLimits());
    (address token, address pool) = _launch(DemoConfig.POOL_ETH);
    _assertStatus(_deliver(_leaderBuys(token, DemoConfig.LEADER_BUY)), IWingmanExecutor.Status.Bought);
    IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
    (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
    uint256 benchOut = _v2AmountOut(_held(token), tokenReserve, wethReserve);
    _leaderSellsAll(token);
    uint256 snapshot = vm.snapshotState();
    uint256 followerWeth = weth.balanceOf(follower);

    vm.expectEmit(address(executor));
    emit IWingmanExecutor.CallbackHandled(exit.eventId, exit.txHash, exit.logIndex, IWingmanExecutor.Status.Exited);
    vm.prank(address(proxy));
    uint256 gasBefore = gasleft();
    executor.onExit(reactive, exit);
    console2.log("demo exit callback gas:", gasBefore - gasleft());

    uint256 slippageBps = (benchOut - (weth.balanceOf(follower) - followerWeth)) * 10_000 / benchOut;
    console2.log("demo exit slippage bps:", slippageBps);
    assertLt(slippageBps, DemoConfig.EXIT_SLIPPAGE_BPS);

    vm.revertToState(snapshot);
    WingmanExecutor.Limits memory tight = _demoLimits();
    tight.exitSlippageBps = slippageBps - 100;
    _setLimits(tight);
    _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.ExitSlippage);
}

/// @dev Where DemoConfig.EXIT_SLIPPAGE_BPS comes from: the leader makes four demo-sized buys in all (we copy the first;
///      the others would be Holding) and dumps them at once. The default follows that exit too: this case's shortfall,
///      rounded up to the next 1000 bps.
function test_demoNumbers_exitSlippageDefaultCoversFourTimesTheLeader() public {
    _setLimits(_demoLimits());
    (address token, address pool) = _launch(DemoConfig.POOL_ETH);
    _assertStatus(_deliver(_leaderBuys(token, DemoConfig.LEADER_BUY)), IWingmanExecutor.Status.Bought);
    for (uint256 i; i < 3; ++i) {
        _leaderBuys(token, DemoConfig.LEADER_BUY);
    }
    IWingmanExecutor.Exit memory exit = _exitAt(token, pool);
    (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
    uint256 benchOut = _v2AmountOut(_held(token), tokenReserve, wethReserve);
    _leaderSellsAll(token);
    uint256 followerWeth = weth.balanceOf(follower);

    _assertStatus(_deliverExit(exit), IWingmanExecutor.Status.Exited);
    uint256 slippageBps = (benchOut - (weth.balanceOf(follower) - followerWeth)) * 10_000 / benchOut;
    console2.log("4x leader dump slippage bps:", slippageBps);
    assertEq(DemoConfig.EXIT_SLIPPAGE_BPS, (slippageBps / 1000 + 1) * 1000, "this case rounded up");
}
```

- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract WingmanExecutorTest`
  Expected: 編譯失敗（沒有 `onExit`、`closePosition`、`NothingToClose`、`BelowMinWethOut`）
- [ ] **Step 3: 實作**
  - `IWingmanExecutor` 加 `onExit`（NatSpec：callback proxy 填入 WingmanReactive 的地址；executor 只收 proxy 送來、且是這個 sender 的）
  - `WingmanExecutor`：`onExit`；`_exit` 照 spec「executor」一節的 1～5 步，第 4 步的基準先依 `wethIs0` 把 `exit.reserve0/1` 換成（WETH、代幣）儲備量，`benchOut = _amountOut(tokens, tokenBench, wethBench)`；`benchOut == 0` → ExitSlippage；`minOut = benchOut * (BPS - exitSlippageBps) / BPS`；`closePosition`；`_quoteSale`、`_sell`。NatSpec 寫明：這一版不看 kind（Reactive 只送 LeaderExit），止盈止損的現價複查是下一項
  - `RecordingExecutor` 加上 Interfaces 列的成員
- [ ] **Step 4: 跑測試**
  Run: `forge test --match-contract WingmanExecutorTest -vv`
  Expected: 全過；印出 demo 的出場回調 gas 和兩個 slippage（估計約 484、1700 bps）
- [ ] **Step 5: 確認 EXIT_SLIPPAGE_BPS**：4 倍情境的斷言若失敗，把 DemoConfig 改成它印出的進位值，並在 spec 的「Demo 數字」記下實測值；沒失敗就只記實測值
- [ ] **Step 6: 跑全部測試**
  Run: `forge test`
  Expected: 93 passed、2 skipped
- [ ] **Step 7: fmt、lint、commit** `feat: follow the leader out of a position and let the owner close one by hand`

### Task 4: WingmanReactive 追蹤持倉、請求出場

**Files:**
- Modify: `src/WingmanReactive.sol`、`test/WingmanReactive.t.sol`、`test/mocks/SwapEmitter.sol`、`test/mocks/RecordingExecutor.sol`、`test/UniswapV2Layout.t.sol`
- Create: `test/mocks/TransferEmitter.sol`

**Interfaces:**
- Consumes: Task 2、3 的 `Exit`、`ExitKind`、`onExit`、`PositionOpened`、`PositionClosed`；`RecordingExecutor.exitCalls()`、`lastExit()`
- Produces:
  - `WingmanReactive`：`struct Reserves { uint112 reserve0; uint112 reserve1; }`、`mapping(address token => address pool) public poolOf;`、`mapping(address pool => Reserves) public reservesOf;`（getter 回傳 `(uint112 reserve0, uint112 reserve1)`）
  - 建構子多訂閱 `(TRADING_CHAIN_ID, address(0), uint256(IERC20.Transfer.selector), uint256(uint160(leader)), REACTIVE_IGNORE, REACTIVE_IGNORE)`；`setExecutor` 在設好之後訂閱 `(TRADING_CHAIN_ID, executor_, <PositionOpened 或 PositionClosed 的 selector>, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE)`
  - Sync 訂閱和取消一律用 `(TRADING_CHAIN_ID, pool, uint256(IUniswapV2Pair.Sync.selector), REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE)`
  - `react()` 依 topic0 分派到 private 的 `_onSwap`（原本的內容）、`_onTransfer`、`_onSync`、`_onPositionOpened`、`_onPositionClosed`；請求回調抽成 `_requestCallback(address executor_, bytes memory payload)`
  - `SwapEmitter.emitSync(uint112 reserve0, uint112 reserve1) external`（NatSpec 改成「假扮池子，發 Swap 和 Sync」）
  - `TransferEmitter.emitTransfer(address from, address to, uint256 value) external`：`emit IERC20.Transfer(from, to, value)`（NatSpec：假扮代幣；任何合約都能發付款人寫 leader 的 Transfer）
  - `RecordingExecutor.emitPositionOpened(address token, address pool, uint112 reserve0, uint112 reserve1) external`（其他欄位填 0：WingmanReactive 只讀 token、pool 和儲備量）、`emitPositionClosed(address token, address pool) external`（`PositionClosed(token, pool, 0, 0)`）

各分派的行為照 spec「WingmanReactive」的表格。`_onTransfer` 的檢查順序：`poolOf[log.contractAddress]` 是 0 → return；`log.data.length != 32` 或金額是 0 → return；否則請求 `onExit`，`eventId = keccak256(abi.encode(log))`，帶 `reservesOf[pool]`、`kind = ExitKind.LeaderExit`。`_onSync`：`reservesOf[pool].reserve0 == 0` 就 return（不在追蹤中）。從 topic 取地址加 `unsafe-typecast` 的 lint 註解，註明 topic 是 executor 事件裡 indexed 的地址。

- [ ] **Step 1: 寫 mock 和會失敗的測試**（`test/WingmanReactive.t.sol`）

setUp 多部署兩個 `TransferEmitter`（`token`、`otherToken`），註冊到 Base Sepolia。新增輔助函式：
- 流程用：`_emitPositionOpened(address token_, address pool_, uint112 reserve0, uint112 reserve1)`、`_emitSync(SwapEmitter pool_, uint112 reserve0, uint112 reserve1)`、`_emitTransfer(TransferEmitter token_, address from, address to, uint256 value)`，都是切到 Base Sepolia、呼叫 mock、切回 Lasna
- 直接呼叫 `react()` 用（照 `_record` 的寫法重建 test-lib 的 LogRecord，opCode 是 topic 數）：`_transferRecord(address token_, address from, address to, bytes memory data)`、`_syncRecord(address pool_, uint112 reserve0, uint112 reserve1)`、`_positionRecord(bytes32 topic0, address token_, address pool_, bytes memory data)`（contractAddress 是 executor）、`_open(address token_, address pool_, uint112 reserve0, uint112 reserve1)`、`_close(address token_, address pool_)`（以系統合約身分送 PositionOpened／PositionClosed；PositionOpened 的 data 是 `abi.encode(uint256(0), uint256(0), reserve0, reserve1, uint256(0), uint256(0))`）

```solidity
function test_leaderTransferOfHeldToken_requestsExitWithRecordedReserves() public {
    _emitPositionOpened(address(token), address(pool), 5e17, 9e26);
    _react(FeeMode.Subsidized); // WingmanReactive starts tracking the pool
    address buyer = makeAddr("buyer");
    _emitTransfer(token, leader, buyer, 1);
    CallbackResult[] memory r = _react(FeeMode.Subsidized);

    assertEq(r.length, 1, "one callback");
    assertEq(r[0].recipient, address(executor));
    assertEq(r[0].gasLimit, 1_000_000);
    assertTrue(r[0].success);
    assertEq(executor.exitCalls(), 1);
    assertEq(executor.lastSender(), address(reactive));
    IWingmanExecutor.Exit memory expected = IWingmanExecutor.Exit({
        eventId: keccak256(abi.encode(_transferRecord(address(token), leader, buyer, abi.encode(1)))),
        txHash: bytes32(0),
        logIndex: 0,
        token: address(token),
        reserve0: 5e17,
        reserve1: 9e26,
        kind: IWingmanExecutor.ExitKind.LeaderExit
    });
    assertEq(abi.encode(executor.lastExit()), abi.encode(expected), "delivered exit");
}

/// Anyone can make a token emit a Transfer from the leader that moves nothing: most ERC-20s let
/// transferFrom(leader, anyone, 0) through without an allowance (address poisoning uses it).
function test_transferThatMovesNothing_requestsNothing() public {
    _open(address(token), address(pool), 5e17, 9e26);
    assertEq(reactive.poolOf(address(token)), address(pool), "held, so only the transfer itself can stop it");
    IReactive.LogRecord memory zero = _transferRecord(address(token), leader, makeAddr("poisoner"), abi.encode(0));
    IReactive.LogRecord memory nft = _transferRecord(address(token), leader, makeAddr("buyer"), ""); // ERC-721 shape
    nft.topic3 = 7;
    nft.opCode = 4;
    IReactive.LogRecord memory twoWords = _transferRecord(address(token), leader, makeAddr("buyer"), abi.encode(1, 2));

    vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
    vm.startPrank(Config.SYSTEM_CONTRACT);
    reactive.react(zero);
    reactive.react(nft);
    reactive.react(twoWords);
    vm.stopPrank();
}

function test_positionClosed_unsubscribesWithTheSameArguments() public {
    _open(address(token), address(pool), 5e17, 9e26);
    vm.expectCall(
        Config.SYSTEM_CONTRACT,
        abi.encodeCall(
            ISubscriptionService.unsubscribe,
            (
                Config.BASE_SEPOLIA_CHAIN_ID,
                address(pool),
                uint256(IUniswapV2Pair.Sync.selector),
                OmniConstants.REACTIVE_IGNORE,
                OmniConstants.REACTIVE_IGNORE,
                OmniConstants.REACTIVE_IGNORE
            )
        )
    );
    _close(address(token), address(pool));
    assertEq(reactive.poolOf(address(token)), address(0));
    (uint112 reserve0,) = reactive.reservesOf(address(pool));
    assertEq(reserve0, 0);

    // Logs the network delivers before the unsubscription takes effect change nothing.
    vm.expectCall(Config.SYSTEM_CONTRACT, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), 0);
    vm.startPrank(Config.SYSTEM_CONTRACT);
    reactive.react(_syncRecord(address(pool), 6e17, 8e26));
    reactive.react(_transferRecord(address(token), leader, makeAddr("buyer"), abi.encode(1)));
    vm.stopPrank();
    (reserve0,) = reactive.reservesOf(address(pool));
    assertEq(reserve0, 0, "a late Sync does not track the pool again");
}
```
- `test_constructor_subscribesToLeaderTransfersOfAnyToken`：`vm.expectCall` subscribe `(Base Sepolia, address(0), uint256(IERC20.Transfer.selector), uint256(uint160(leader)), IGNORE, IGNORE)`，再 `new WingmanReactive(...)`
- `test_setExecutor_subscribesToTheExecutorsPositionEvents`：新部署一個（`_deployReactive(makeAddr("other leader"))`），兩個 `vm.expectCall`（PositionOpened、PositionClosed，contract 是 executor、topic 1～3 都是 IGNORE），follower `setExecutor`
- `test_positionOpened_tracksThePoolAndSubscribesToItsSync`：`vm.expectCall` subscribe，參數和上面 unsubscribe 那組逐字相同；`_open(token, pool, 5e17, 9e26)`；`poolOf(token) == pool`、`reservesOf(pool) == (5e17, 9e26)`
- `test_syncAfterPositionOpened_updatesTheExitBenchmark`：`_emitPositionOpened` → `_react`（這一輪結束時 Sync 訂閱生效）→ `_emitSync(pool, 6e17, 8e26)` → `_react` → `reservesOf(pool) == (6e17, 8e26)` → `_emitTransfer(token, leader, buyer, 1)` → `_react` → `lastExit()` 的儲備量是 (6e17, 8e26)
- `test_leaderTransferOfTokenNotHeld_requestsNothing`：持有 `token`，leader 轉出 `otherToken` → `_callbackRequests() == 0`
- `test_reopenedPosition_isTrackedAgain`：`_open`（5e17, 9e26）、`_close`，再 `vm.expectCall` 同一組 subscribe、`_open`（6e17, 8e26）→ `poolOf`、`reservesOf` 是新的值
- `test_react_gasStaysFarBelowTheCap` 加量兩條路徑：PositionOpened（含訂閱）、持倉代幣的 Transfer（請求出場）；各自 `console2.log`，都 `< 300_000`

`test/UniswapV2Layout.t.sol` 新增（import forge-std 的 `IERC20`）：
```solidity
/// @dev ERC-20 Transfer: keccak256("Transfer(address,address,uint256)"), with the sender in topic1
///      (https://eips.ethereum.org/EIPS/eip-20). WingmanReactive follows the leader's exits by topic1.
bytes32 internal constant ERC20_TRANSFER_TOPIC0 = 0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef;

function test_erc20TransferLayoutMatchesTheStandard() public {
    assertEq(IERC20.Transfer.selector, ERC20_TRANSFER_TOPIC0, "Transfer topic0");
    address from = makeAddr("from");
    address to = makeAddr("to");
    vm.recordLogs();
    emit IERC20.Transfer(from, to, 5);
    Vm.Log[] memory logs = vm.getRecordedLogs();
    assertEq(logs[0].topics.length, 3, "Transfer indexes exactly from and to");
    assertEq(logs[0].topics[1], bytes32(uint256(uint160(from))), "sender is topic1");
    assertEq(logs[0].data, abi.encode(uint256(5)), "the amount is the only data word");
}
```

- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract "WingmanReactiveTest|UniswapV2LayoutTest"`
  Expected: 編譯失敗（沒有 `poolOf`、`reservesOf`）；補上空的宣告後，新測試因為沒有訂閱、沒有請求而失敗
- [ ] **Step 3: 實作 `WingmanReactive`**：照 Interfaces 和上面的分派說明；合約的 NatSpec 改成「跟買、也跟著出場」；`react()` 的 NatSpec 指向 leader-exit 的 spec
- [ ] **Step 4: 跑全部測試**
  Run: `forge test -vv --match-contract WingmanReactiveTest`，再 `forge test`
  Expected: 前者印出三條路徑的 react() gas；後者 103 passed、2 skipped
- [ ] **Step 5: fmt、lint、commit** `feat: track held pools and request the exit when the leader moves a held token out`

### Task 5: EndToEnd：完整出場迴圈

**Files:**
- Modify: `test/EndToEnd.t.sol`

**Interfaces:**
- Consumes: 前面各 task 的全部合約；`reactive.poolOf`、`reactive.reservesOf`、`executor.closePosition`、`router.sell`
- Produces: `_launch` 也註冊新發的幣（不然它的 Transfer 會被 test-lib 丟掉）；`_leaderSellsAll(address token)`（切到 Base Sepolia、leader 授權 router、`router.sell(token, 0)`、切回 Lasna）

每個測試的開頭相同：`_launch`、`_leaderBuys`、`_react`（跟買的回調）、`_react`（WingmanReactive 處理 PositionOpened：開始追蹤、訂閱 Sync）。

- [ ] **Step 1: 寫測試**

```solidity
function test_leaderExit_isFollowedThroughTheLoop() public {
    (address token, address pool) = _launch();
    _leaderBuys(token);
    _react(FeeMode.Subsidized); // the copy buy
    _react(FeeMode.Subsidized); // PositionOpened: WingmanReactive tracks the pool and subscribes to its Sync
    assertEq(reactive.poolOf(token), pool);
    uint256 followerWeth = weth.balanceOf(follower);
    _leaderSellsAll(token);

    CallbackResult[] memory r = _react(FeeMode.Subsidized); // the leader's Transfer: onExit
    assertEq(r.length, 1, "one callback");
    assertTrue(r[0].success);
    Handled[] memory h = _handled();
    assertEq(h.length, 1);
    _assertStatus(h[0].status, IWingmanExecutor.Status.Exited);
    assertGt(weth.balanceOf(follower), followerWeth, "the sale pays the follower");
    assertEq(IERC20(token).balanceOf(address(executor)), 0, "the whole position is sold");

    _react(FeeMode.Subsidized); // PositionClosed
    assertEq(reactive.poolOf(token), address(0), "no longer tracked");
    (uint112 reserve0, uint112 reserve1) = reactive.reservesOf(pool);
    assertEq(reserve0, 0);
    assertEq(reserve1, 0);
}
```
- `test_tradeAfterTheCopy_becomesTheExitBenchmark`：開頭之後 market 用 router 買 `DemoConfig.LEADER_BUY`、`_react` → `reservesOf(pool)` 等於池子當下的 `getReserves()`；leader 全部賣掉、`_react` → Exited
- `test_manualClose_stopsFollowingTheExit`：開頭之後 follower `closePosition(token, 0)`、`_react` → `poolOf(token) == address(0)`；leader 全部賣掉、`_react` → `_countEmitted(Config.SYSTEM_CONTRACT, OmniConstants.TOPIC_CALLBACK_REQUEST) == 0`
- `test_zeroTransferFromByAnyone_doesNotExit`：開頭之後陌生人呼叫真的 MemeToken `transferFrom(leader, 自己, 0)`（demo 的 ERC20 允許：`allowance -= 0` 不會出錯）、`_react` → 沒有 CallbackRequest、executor 仍持有倉位、`poolOf(token) == pool`

- [ ] **Step 2: 跑測試**
  Run: `forge test --match-contract EndToEndTest -vv`
  Expected: 7 passed。某一輪的預期不對時，先對照 test-lib 的規則再改測試：回調發出的 log 下一輪才處理；`react()` 裡新增的訂閱在那一輪結束時生效
- [ ] **Step 3: 跑全部測試**
  Run: `forge test`
  Expected: 107 passed、2 skipped
- [ ] **Step 4: fmt、lint、commit** `test: follow a leader exit through the whole loop`
- [ ] **Step 5: 寫審查指示、交給使用者**（審查的五個函式到這裡已定案；Fable 和第 6、7 步同時進行，Fable 只讀、只列問題）
  寫進 `.superpowers/sdd/2026-12-04-leader-exit/review-brief.md`（git 不追蹤），並在對話裡貼出全文給使用者轉貼：
  - 範圍：`WingmanExecutor` 的 `onExit`、`_exit`、`closePosition`、`_quoteSale`、`_sell`（spec「executor」一節；
    相關型別在 `IWingmanExecutor`）
  - 要看的點：錢只能去 OWNER、WETH 不停在 executor；先改狀態再對外呼叫；回調條件不符 return、不 revert；`wethIs0` 和基準儲備量的方向；
    基準量是 0 不賣；minOut 的算式和 exitSlippageBps 的邊界；倉位數和 Position 的增減；每次賣出都發 PositionClosed；
    重送、手動平倉後才到的回調
  - 跑測試要用自己的輸出資料夾，不和主視窗同時寫 `out/`、`cache/`：
    `forge test --match-contract WingmanExecutorTest --out /tmp/fable-out --cache-path /tmp/fable-cache`
  - 不改檔、不 commit；結果列成清單，每條附檔名行號、會出什麼事、建議怎麼修
  交出指示後不等結果，直接做第 6 步

### Task 6: 腳本 07 和共用的預演工具

**Files:**
- Create: `script/Rehearsal.sol`、`script/07_LeaderSell.s.sol`
- Modify: `script/06_LeaderBuy.s.sol`、`test/DeployScripts.t.sol`

**Interfaces:**
- Consumes: `WingmanExecutor`（`FACTORY()`、`WETH()`、`onExit`、`positionOf`）、`V2Router.sell`、`IWingmanExecutor.Exit`
- Produces:
  - `library Rehearsal`：`function statusName(IWingmanExecutor.Status status) internal pure returns (string memory)`（照 enum 順序的 16 個名稱）、`function handledStatus(Vm.Log[] memory logs, address executor) internal pure returns (IWingmanExecutor.Status)`（就是 06 現在的 `_handledStatus`）；06 改用它，刪掉自己的兩個 private 函式
  - `contract LeaderSell is Script { function run() external returns (IWingmanExecutor.Status status, uint256 callbackGas) }`

07 的 `run()`，照 06 的結構：
1. 不是 Base Sepolia → `revert("run with --rpc-url base_sepolia")`；從 .env 讀 LEADER、ROUTER、TOKEN、EXECUTOR、REACTIVE
2. pool = `executor.FACTORY().getPair(token, address(executor.WETH()))`，讀 `getReserves()`：WingmanReactive 在 leader 賣出前記的基準（假設它看過跟買後的每一筆 Sync）
3. `vm.recordLogs()`；廣播：`IERC20(token).approve(router, type(uint256).max)`、`router.sell(token, 0)`
4. 從 log 找 TOKEN 發出、topics[1] 是 LEADER 的 Transfer；找不到 → `revert("rehearsal: this sell is not from LEADER; run it with --account leader")`
5. 組 `Exit({ eventId: keccak256(abi.encode(entry.emitter, entry.topics, entry.data)), txHash: 0, logIndex: 0, token, reserve0, reserve1, kind: LeaderExit })`；`vm.recordLogs()`、以 `Config.BASE_SEPOLIA_CALLBACK_PROXY` 身分呼叫 `executor.onExit(reactive, exit)`、量 gas；狀態不是 Exited → `revert(string.concat("rehearsal: exit would be ", Rehearsal.statusName(status)))`
6. 印出「Rehearsal on the fork: Exited, callback gas %s」和「Once the sell is mined: bash script/trace.sh <its transaction hash>」

- [ ] **Step 1: 寫會失敗的測試**（`test/DeployScripts.t.sol`）
  - `test_scripts_refuseTheWrongChain`：加 `LeaderSell`，預期 `BASE_ONLY`
  - `test_baseSepoliaSteps_rehearseTheCopyBuy` 在最後（LEADER 已經被設成別人）接著：
```solidity
// Step 07 by an account other than the leader: WingmanReactive would never see that sell.
LeaderSell leaderSell = new LeaderSell();
vm.expectRevert(bytes("rehearsal: this sell is not from LEADER; run it with --account leader"));
leaderSell.run();

vm.setEnv("LEADER", vm.toString(DEFAULT_SENDER));
uint256 ownerWeth = IERC20(Config.BASE_SEPOLIA_WETH).balanceOf(DEFAULT_SENDER);
(IWingmanExecutor.Status exitStatus, uint256 exitGas) = leaderSell.run();
assertEq(uint256(exitStatus), uint256(IWingmanExecutor.Status.Exited));
(uint256 tokens,,) = executor.positionOf(token);
assertEq(tokens, 0, "the position is closed");
assertGt(IERC20(Config.BASE_SEPOLIA_WETH).balanceOf(DEFAULT_SENDER), ownerWeth, "the owner got the WETH");
emit log_named_uint("exit callback gas on the fork", exitGas);
```
  測試名稱改成 `test_baseSepoliaSteps_rehearseTheCopyBuyAndExit`，NatSpec 補上 07
- [ ] **Step 2: 跑測試確認失敗**
  Run: `forge test --match-contract DeployScriptsTest`
  Expected: 編譯失敗（沒有 `LeaderSell`）
- [ ] **Step 3: 實作** `Rehearsal`、07，改 06
- [ ] **Step 4: 跑本機和 fork 測試**
  Run: `forge test && forge test --match-contract DeployScriptsTest --fork-url base_sepolia`
  Expected: 本機 107 passed、2 skipped；fork 上 Base Sepolia 那個測試通過，印出跟買和出場的回調 gas
- [ ] **Step 5: fmt、lint、commit** `feat: add step 07, the leader's sell, with a rehearsal of the exit`

### Task 7: trace.sh 支援出場、`--status` 顯示 TOKEN 的倉位

**Files:**
- Modify: `script/trace.sh`

**Interfaces:**
- Consumes: `positionOf(address)(uint256,uint256,uint256)`（executor）、`poolOf(address)(address)`、`LEADER()(address)`（WingmanReactive）、`limits()` 的八個 uint256、`rnk_getFilters` 的格式（spec「腳本和 trace」：`{Uid, ChainId, Contract, Topics[4], Configs[{Contract, RvmId, Active}]}`，萬用字元是 null）

- [ ] **Step 1: 改 trace.sh**
  - `STATUS_NAMES` 補 `Exited NoPosition ExitSlippage`
  - `limits()` 的回傳型別改成八個 uint256
  - 標籤：`trace_one` 的「Leader buy」、`--recent` 的表頭「Leader buy (Base Sepolia)」和最後一行的「Leader buy -> callback」都改成「Leader trade」；檔頭的用法說明一併改
  - 來源交易的提示：收據裡既沒有 Swap 也沒有 Transfer（`cast sig-event "Transfer(address,address,uint256)"`）才印「this transaction emitted no Swap and no Transfer, so there is no leader trade in it to follow」
  - `--status`：`rnk_getFilters` 只抓一次（存進 `mktemp` 的暫存檔，結束時刪掉），訂閱的檢查和 TOKEN 那一行共用
  - 原本的「Subscription」一行（只看 WingmanReactive 現有的訂閱是否都 Active，少了一個也看不出來）換成四行，各自要找到條件相符、
    而且 WingmanReactive 的 config 是 Active 的 filter；ChainId 都是 84532，leader 從 WingmanReactive 的 `LEADER()` 讀：
    - 「Leader buys」：Contract null、Topics `[Swap, null, leader, null]`
    - 「Leader exits」：Contract null、Topics `[Transfer, leader, null, null]`
    - 「Positions opened」：Contract = EXECUTOR、Topics `[PositionOpened, null, null, null]`
    - 「Positions closed」：Contract = EXECUTOR、Topics `[PositionClosed, null, null, null]`
    找不到 → PROBLEM「not registered (deployed moments ago, or setExecutor not run)」；找到但不是 Active → PROBLEM
    「inactive: WingmanReactive owes lREACT」。topic0 用 `cast sig-event` 算
  - .env 有 TOKEN 時多一行「Position in TOKEN」：
    - 讀不到 executor 的 `positionOf(TOKEN)` → PROBLEM「cannot read positionOf(TOKEN) on the executor」
    - 持有量是 0 → OK「none (not bought yet, or already exited)」
    - WingmanReactive 的 `poolOf(TOKEN)` 是 0 → PROBLEM「the executor holds <量> but WingmanReactive has not seen PositionOpened yet: wait a few seconds before step 07」
    - filter 裡沒有「ChainId 84532、Contract = 那個池子、Topics[0] = Sync」且 WingmanReactive 的 config 是 Active 的 → PROBLEM「… the Sync subscription on <pool> is not active yet」
    - 都有 → OK「executor holds <量>; WingmanReactive tracks pool <pool>; Sync subscription active」
- [ ] **Step 2: 驗證**
  - `bash -n script/trace.sh`：沒有輸出
  - `bash script/trace.sh 0xcc56e890cbc4aa64913a22f28761da23f288cc5c3edd74a82d3bd4ccdbfcad8e`：三跳都在、標籤是 Leader trade、狀態 Bought
  - `bash script/trace.sh --recent 1`：列出同一筆
  - `bash script/trace.sh --status`：對著還在鏈上的 12/4 舊部署跑，「Leader buys」OK；「Leader exits」「Positions opened」
    「Positions closed」是 PROBLEM（舊版沒有這些訂閱）；「Follower's WETH」和「Position in TOKEN」也是 PROBLEM（舊 executor 的
    `limits()` 只回五個值、`positionOf` 只回一個）。這些都是預期的，新部署上的完整檢查在 Task 9
- [ ] **Step 3: commit** `feat: trace exits and show whether WingmanReactive tracks TOKEN`

### Task 8: 更新 CLAUDE.md、修審查找到的問題

**Files:**
- Modify: `CLAUDE.md`；審查找到的問題所在的檔案

- [ ] **Step 1: 更新 CLAUDE.md**（內容照 spec，用中文）
  - 目錄地圖：`script/` 加 `Rehearsal.sol`（06、07 預演共用：狀態名稱、從 log 讀 CallbackHandled 的狀態）；mocks 加「發 Transfer 的假代幣」
  - 偵測規則的「賣出」改寫：Transfer 訂閱、只處理有倉位且金額大於 0 的（任何人都能對 leader 做 0 元 transferFrom）、持倉狀態從 PositionOpened／PositionClosed 得知（setExecutor 時訂閱）、持倉期間動態訂閱 Sync 記最新儲備量（起始值來自 PositionOpened）、放進出場回調當基準
  - 偵測規則的「止盈止損」改寫：PositionOpened 已帶止盈價、止損價（UQ112x112，相對於均價），Sync 已在追蹤；剩下收到 Sync 時比價、觸發後冷卻、executor 抵達時用現價複查；WingmanReactive 要加 WETH 地址（建構子參數）才分得出儲備量哪邊是 WETH
  - 交易方式：出場（leader 出場、止盈止損）的最少收到量 = Reactive 記的儲備量算出的量 ×（1 − exitSlippageBps），不到就回 ExitSlippage、倉位留著；owner 用 `closePosition` 手動平倉（所得只轉回 owner）
  - 已知限制：加上 spec「已知限制」的五點
  - 地址與常數：「止盈止損那一項會給 PositionOpened 加欄位」改成「介面在 leader 出場那一項已定成最終版；止盈止損改的是邏輯，仍要重新部署」；試跑那段改成「還有倉位的幣會被 Holding 擋下；倉位在 leader 出場或 closePosition 後關閉」；重新部署那段補「新版 executor 的倉位可以先用 closePosition 賣掉；12/4 那一版沒有這個函式，裡面的代幣拿不出來」
  - 待決定：刪掉「出場賣單的最低收到量」；「取消訂閱當作停止跟單」那條改成在止盈止損那一項決定
  - 進度：止盈止損那一項的說明改成剩下的工作（比價觸發、冷卻、現價複查、Reactive 的 WETH 地址）；README、影片那一項加 spec「給 README 和影片」的兩點。這一項先不勾，Task 9 跑通才勾
- [ ] **Step 2: commit** `docs: record the exit rules and limits in the project guide`
- [ ] **Step 3: 修審查找到的問題**（第 5 步交出的審查；結果還沒回來就先做 Step 1、2，再等）：逐條核實，真的問題先寫會失敗的測試再修，
  每條一個 commit（`fix: …`）；不同意的寫明理由回給使用者

### Task 9: 測試網檢查點（使用者廣播，我在每步之間模擬和檢查）

每一步：我先用 `--sender <地址>` 模擬，把指令和白話說明給使用者，使用者加 `--account <帳號> --broadcast --slow` 執行。部署出來的地址由我從 `broadcast/…/run-latest.json` 填進 .env（上一輪使用者同意過的做法），再跑 `--status` 或唯讀查詢確認。

- [ ] **Step 1: 查餘額**：三個帳號在 Base Sepolia 的 ETH、follower 在 Lasna 的 lREACT、舊 WingmanReactive 的 lREACT、舊 executor 的 ETH
- [ ] **Step 2: 舊部署收尾**（使用者執行；舊地址見 deploy-trace spec 的「實測結果」：WingmanReactive `0x2c260CB28A9cc3769098c6219397305Fd798d730`、executor `0x636c4b0d5361AdCb259C1edA338fc32dDd685a7b`）。先撤授權：舊 Reactive 還有錢時，leader 的下一筆買單會讓舊 executor 動用 follower 的 WETH
```
cast send 0x4200000000000000000000000000000000000006 "approve(address,uint256)" 0x636c4b0d5361AdCb259C1edA338fc32dDd685a7b 0 --account follower --rpc-url base_sepolia
cast send 0x636c4b0d5361AdCb259C1edA338fc32dDd685a7b "withdrawEth(uint256)" <舊 executor 的 ETH 餘額> --account follower --rpc-url base_sepolia
cast send 0x2c260CB28A9cc3769098c6219397305Fd798d730 "withdraw(uint256)" <舊 Reactive 的 lREACT 餘額> --account follower --rpc-url lasna
```
- [ ] **Step 3: 部署 01～05**
```
forge script script/01_DeployMarket.s.sol   --rpc-url base_sepolia --account market   --broadcast --slow
forge script script/02_DeployReactive.s.sol --rpc-url lasna        --account follower --broadcast --slow
forge script script/03_DeployExecutor.s.sol --rpc-url base_sepolia --account follower --broadcast --slow
forge script script/04_SetExecutor.s.sol    --rpc-url lasna        --account follower --broadcast --slow
```
  04 之後 `bash script/trace.sh --status` 全部 OK：四個固定訂閱都 Active（TOKEN 還是舊的幣，新 executor 沒有它的倉位，那一行顯示 none）；再跑
```
forge script script/05_Launch.s.sol         --rpc-url base_sepolia --account market   --broadcast --slow
```
- [ ] **Step 4: 買進**：模擬 06（預演必須是 Bought）→ 使用者執行
```
forge script script/06_LeaderBuy.s.sol      --rpc-url base_sepolia --account leader   --broadcast --slow
```
  → `bash script/trace.sh <06 的交易雜湊>` 三跳都在、Bought
- [ ] **Step 5: 等 Reactive 開始追蹤**：`bash script/trace.sh --status` 的「Position in TOKEN」顯示 executor 有倉位、WingmanReactive 在追蹤、Sync 訂閱 Active，才往下走
- [ ] **Step 6: 賣出**：模擬 07（預演必須是 Exited）→ 使用者執行
```
forge script script/07_LeaderSell.s.sol     --rpc-url base_sepolia --account leader   --broadcast --slow
```
  → `bash script/trace.sh <07 的交易雜湊>` 三跳都在、Exited；`--status` 的「Position in TOKEN」變成 none
- [ ] **Step 7: 記錄**：spec 新增「實測結果」：合約地址和部署交易、兩條流程的三個交易雜湊和延遲、follower 的 WETH 前後、實收費用（WingmanReactive 在請求出場那一塊前後的 lREACT 差；executor 在出場回調那一塊前後的 ETH 差）、預演量到的出場回調 gas；一整輪（買進到出場）WingmanReactive 用掉多少 lREACT（06 前、出場後的餘額差），據此核對 DemoConfig 裡 REACTIVE_FUNDING 的「約夠八輪」，並提醒使用者止盈止損重新部署前要不要多領
- [ ] **Step 8: 勾掉 CLAUDE.md 的這一項；commit** spec、CLAUDE.md、`broadcast/` 的部署紀錄：`docs: record the testnet run of the leader exit`；告訴使用者可以 /clear
