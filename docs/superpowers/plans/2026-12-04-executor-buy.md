# executor 買進 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** WingmanExecutor 的買進回調：收到 leader 的 Swap 後重新檢查，通過就用 owner 的 WETH 直接對池子跟買，每次回調都用 `CallbackHandled` 記下結果。

**Architecture:** 跨鏈介面（`LeaderSwap`、`Status`、事件、`onLeaderSwap`）只在 `IWingmanExecutor`。`WingmanExecutor` 繼承 reactive-lib-omni 的 `AbstractCallback`，回調照 spec「回調流程」的 11 步依序檢查，不過就 return 狀態；全部通過才記帳、`transferFrom`、`swap`。單元測試直接假扮 callback proxy，用 `src/demo` 的市場當真實池子；每個 task 先寫會失敗的測試，再補對應的檢查。

**Tech Stack:** Solidity 0.8.29（cancun、via_ir）、Foundry 1.10、forge-std v1.15.0、reactive-lib-omni v0.1.0

**Spec:** `docs/superpowers/specs/2026-12-04-executor-buy-design.md`

## Global Constraints

- `pragma solidity 0.8.29;`；import 寫成 `import { X } from "...";`；每次 commit 前跑 `forge fmt`，`forge build` 不能出現新的 lint 提示
- 程式碼、註解、commit 訊息用英文；commit 訊息最後一行 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`
- immutable 和 constant 用 SCREAMING_SNAKE_CASE（forge lint）
- 回調同時掛 `onlyServiceProvider` 和 `onlyCallbackSender(callbackSender)`，兩道都不能拿掉
- 條件不符就 return 對應的 `Status`，不 revert；eventId 在任何外部呼叫之前標記
- 不能有把錢轉到 owner 以外地址的路徑（AbstractPayer 付給 callback proxy 的除外）；WETH 不停留在 executor
- `Status` 的成員和順序照 spec，之後只往後加
- 不用 Reactive 舊 API（vmOnly、rnOnly、emit Callback、ReactVM）

## Review Focus

1. 真的 Uniswap V2 池子把 token0、token1 存在 storage（冷讀約 2,500 gas）；gas 上限太低的話，搬主網後每筆都被判成 NotFactoryPool → Task 2 `test_poolReads_fitStorageBasedPool`
2. 數字剛好落在邊界時要能買：leader 剛好等於門檻、今天剛好花到每日上限、授權額度剛好等於金額 → Task 3、Task 4 的邊界斷言
3. UTC 午夜一過，每日額度要重新計算 → Task 4 `test_skips_overDailyCap_thenNextUtcDayBuys`
4. 被擋下的事件之後重送，不能補買（訊號已經過時）→ Task 2 `test_skippedEventStaysHandled`
5. 限額設錯（單筆上限 0）要 return，不能 revert → Task 5 `test_zeroSizedBuy_skipsWithoutReverting`

---

### Task 1: 介面和核心買進（成交、權限、去重、工廠檢查、限額設定）

**Files:**
- Create: `src/interfaces/IWingmanExecutor.sol`, `src/interfaces/ILaunchpad.sol`, `src/WingmanExecutor.sol`, `script/DemoConfig.sol`, `test/WingmanExecutor.t.sol`, `test/mocks/MockCallbackProxy.sol`
- Modify: `src/demo/Launchpad.sol`（`contract Launchpad is ILaunchpad`；編譯器要求的話 `isLaunched` 加 `override`）

**Interfaces:**
- Produces:
  - `IWingmanExecutor`：`LeaderSwap`、`Status`、`CallbackHandled`、`PositionOpened`、`onLeaderSwap`，逐字照 spec 的「介面」一節；`Status` 上方註明 append only
  - `interface ILaunchpad { function isLaunched(address token) external view returns (bool); }`
  - `library DemoConfig { uint256 internal constant FEE_BPS = 30; }`（demo V2Pair 的 0.3%；Task 5 再加其他數字）
  - `contract WingmanExecutor is IWingmanExecutor, AbstractCallback`
    - `struct Limits { uint256 maxPerTrade; uint256 dailyCap; uint256 minLeaderWeth; uint256 maxDriftBps; uint256 maxPositions; }`
    - `constructor(IPayable callbackProxy, address reactive, IERC20 weth, IUniswapV2Factory factory, ILaunchpad launchpad, uint256 feeBps, Limits memory limits_)`，`OWNER = msg.sender`，emit `LimitsSet`
    - public：`OWNER`、`WETH`、`FACTORY`、`LAUNCHPAD`、`FEE_BPS`（immutable）；`limits()`、`handled(bytes32)`、`positionOf(address)`、`openPositions()`、`spentDay()`、`spentToday()`
    - `function setLimits(Limits calldata limits_) external`（onlyOwner）；`event LimitsSet(Limits limits)`；`error NotOwner()`
  - `contract MockCallbackProxy is IPayable`：`setDebt(uint256)`、`debt(address) returns (uint256)`、`receive()`
  - 測試輔助函式（之後的 task 共用）：`_rebuild()`、`_useWethAt(address)`、`_deployExecutor(IUniswapV2Factory) returns (WingmanExecutor)`、`_testLimits() returns (WingmanExecutor.Limits memory)`、`_setLimits(WingmanExecutor.Limits memory)`、`_launch(uint256 eth) returns (address token, address pool)`、`_leaderBuys(address token, uint256 eth) returns (IWingmanExecutor.LeaderSwap memory)`、`_swapFor(address pool, address token, uint256 wethIn, uint256 tokenIn, uint256 wethOut, uint256 tokenOut) returns (IWingmanExecutor.LeaderSwap memory)`、`_newSwap(address pool, uint256 amount0In, uint256 amount1In, uint256 amount0Out, uint256 amount1Out) returns (IWingmanExecutor.LeaderSwap memory)`、`_deliver(IWingmanExecutor.LeaderSwap memory) returns (IWingmanExecutor.Status)`、`_assertStatus(IWingmanExecutor.Status actual, IWingmanExecutor.Status expected)`、`_reserves(address pool, address token) returns (uint256 tokenReserve, uint256 wethReserve)`、`_v2AmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)`

- [ ] **Step 1: 寫測試骨架和會失敗的測試**

骨架（`test/WingmanExecutor.t.sol`，`contract WingmanExecutorTest is Test`）：
- 角色：`reactive`、`follower`、`leader`、`market` 用 `makeAddr`；`proxy = new MockCallbackProxy()`
- 常數：`POOL_ETH = 1 ether`、`LEADER_BUY = 0.01 ether`
- `_testLimits()`：`maxPerTrade 0.005 ether, dailyCap 0.05 ether, minLeaderWeth 0.001 ether, maxDriftBps 2000, maxPositions 3`
- `setUp()`：`weth = new WETH(); factory = new V2Factory(); _rebuild();`
- `_rebuild()`：部署 `Launchpad`、`V2Router`、`executor = _deployExecutor(factory)`；follower 包 1 ether WETH、`approve(executor, type(uint256).max)`
- `_useWethAt(at)`：`deployCodeTo("WETH.sol:WETH", at)` 後 `_rebuild()`（同 DemoMarket.t.sol）
- `_deployExecutor(f)`：以 follower 身分 `new WingmanExecutor(IPayable(payable(address(proxy))), reactive, weth, f, launchpad, DemoConfig.FEE_BPS, _testLimits())`
- `_launch`：`hoax(market, eth)` 後 `launchpad.launch`
- `_leaderBuys`：`hoax(leader, eth)` 後 `router.buy`，用回傳的量組 `_swapFor(pool, token, eth, 0, 0, out)`
- `_swapFor` 依 `address(weth) < token` 把 WETH／代幣的量放進 amount0／amount1，再呼叫 `_newSwap`
- `_newSwap`：`++nonce`；`eventId = keccak256(abi.encode("event", nonce))`、`txHash = bytes32(nonce)`、`logIndex = nonce`、`leader = leader`
- `_deliver`：`vm.recordLogs()`，以 proxy 身分呼叫 `onLeaderSwap(reactive, swap)`，從 log 裡找 executor 的 `CallbackHandled`，decode data 的 `(uint256 logIndex, Status status)` 回傳 status
- `_assertStatus`：`assertEq(uint256(actual), uint256(expected), "status")`

```solidity
function test_buy_copiesLeaderAtPoolPrice() public {
    _useWethAt(address(0x1000)); // WETH is token0
    (address token, address pool) = _launch(POOL_ETH);
    assertEq(IUniswapV2Pair(pool).token0(), address(weth));
    IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
    (uint256 tokenReserve, uint256 wethReserve) = _reserves(pool, token);
    uint256 expectedOut = _v2AmountOut(0.005 ether, wethReserve, tokenReserve);
    uint256 followerWeth = weth.balanceOf(follower);

    vm.expectEmit(address(executor));
    emit IWingmanExecutor.PositionOpened(token, pool, 0.005 ether, expectedOut);
    vm.expectEmit(address(executor));
    emit IWingmanExecutor.CallbackHandled(swap.eventId, swap.txHash, swap.logIndex, IWingmanExecutor.Status.Bought);
    vm.prank(address(proxy));
    executor.onLeaderSwap(reactive, swap);

    assertEq(weth.balanceOf(follower), followerWeth - 0.005 ether, "WETH comes from the owner");
    assertEq(IERC20(token).balanceOf(address(executor)), expectedOut, "tokens go to the executor");
    assertEq(weth.balanceOf(address(executor)), 0, "WETH never stays in the executor");
    assertEq(executor.positionOf(token), expectedOut);
    assertEq(executor.openPositions(), 1);
    assertEq(executor.spentToday(), 0.005 ether);
}

function test_buy_worksWithWethAsToken1() public {
    _useWethAt(address(type(uint160).max));
    (address token, address pool) = _launch(POOL_ETH);
    assertEq(IUniswapV2Pair(pool).token1(), address(weth));
    _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
    assertGt(IERC20(token).balanceOf(address(executor)), 0);
}

function test_buy_sizeIsLeaderAmountCappedAtMaxPerTrade() public {
    (address big,) = _launch(POOL_ETH);
    (address small,) = _launch(POOL_ETH);
    uint256 before = weth.balanceOf(follower);
    _assertStatus(_deliver(_leaderBuys(big, 0.01 ether)), IWingmanExecutor.Status.Bought);
    assertEq(before - weth.balanceOf(follower), 0.005 ether, "capped at maxPerTrade");
    _assertStatus(_deliver(_leaderBuys(small, 0.002 ether)), IWingmanExecutor.Status.Bought);
    assertEq(before - weth.balanceOf(follower), 0.007 ether, "same as the leader below the cap");
}

function test_callback_onlyFromCallbackProxy() public {
    (address token,) = _launch(POOL_ETH);
    IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
    address stranger = makeAddr("stranger");
    vm.prank(stranger);
    vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, stranger, address(proxy)));
    executor.onLeaderSwap(reactive, swap);
}

function test_callback_onlyFromWingmanReactive() public {
    (address token,) = _launch(POOL_ETH);
    IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
    address impostor = makeAddr("impostor");
    vm.prank(address(proxy));
    vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, impostor, reactive));
    executor.onLeaderSwap(impostor, swap);
}

function test_sameEventIsHandledOnce() public {
    (address token,) = _launch(POOL_ETH);
    IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
    _assertStatus(_deliver(swap), IWingmanExecutor.Status.Bought);
    uint256 afterFirst = weth.balanceOf(follower);
    _assertStatus(_deliver(swap), IWingmanExecutor.Status.Duplicate);
    assertEq(weth.balanceOf(follower), afterFirst, "no second buy");
    assertEq(executor.openPositions(), 1);
}

function test_skips_unregisteredCloneOfAPool() public {
    (address token, address pool) = _launch(POOL_ETH);
    IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
    // Same V2Pair code over the same tokens, but not created by the factory.
    swap.pool = address(new V2Pair(IUniswapV2Pair(pool).token0(), IUniswapV2Pair(pool).token1()));
    uint256 before = weth.balanceOf(follower);
    _assertStatus(_deliver(swap), IWingmanExecutor.Status.NotFactoryPool);
    assertEq(weth.balanceOf(follower), before, "no WETH leaves the owner");
}

function test_setLimits_onlyOwner() public {
    WingmanExecutor.Limits memory limits = _testLimits();
    limits.maxPositions = 1;
    vm.prank(makeAddr("stranger"));
    vm.expectRevert(WingmanExecutor.NotOwner.selector);
    executor.setLimits(limits);

    vm.expectEmit(address(executor));
    emit WingmanExecutor.LimitsSet(limits);
    _setLimits(limits);
    (,,,, uint256 maxPositions) = executor.limits();
    assertEq(maxPositions, 1);
}
```

- [ ] **Step 2: 跑測試確認失敗**

Run: `forge test --match-contract WingmanExecutorTest`
Expected: 編譯失敗（`WingmanExecutor`、`IWingmanExecutor` 等還不存在）

- [ ] **Step 3: 實作介面、DemoConfig、MockCallbackProxy、Launchpad 宣告和 executor**

`onLeaderSwap(address callbackSender, LeaderSwap calldata swap) external onlyServiceProvider onlyCallbackSender(callbackSender)` 只做一件事：`emit CallbackHandled(swap.eventId, swap.txHash, swap.logIndex, _copyBuy(swap))`。
`_copyBuy(LeaderSwap calldata) private returns (Status)` 這一步只寫測試需要的部分，順序照 spec：
1. `handled[eventId]` → Duplicate；否則先標記
2. 直接呼叫 `IUniswapV2Pair(pool).token0()`、`token1()`（Task 2 換成限制 gas 的讀法）；`FACTORY.getPair(token0, token1) != pool` → NotFactoryPool
3. `wethIs0 = token0 == address(WETH)`；代幣是另一邊；依此取出 leader 的 `wethIn` 和 `tokenOut`
4. 金額 = `min(wethIn, maxPerTrade)`
5. `getReserves` 後算買到的量：`amountInWithFee = amount * (BPS - FEE_BPS)`、`out = amountInWithFee * tokenReserve / (wethReserve * BPS + amountInWithFee)`，`BPS = 10_000`
6. 先記帳：`today = block.timestamp / 1 days`，`spentToday` 在 `spentDay != today` 時從 0 算起；`positionOf[token] = out`；`++openPositions`
7. `WETH.transferFrom(OWNER, pool, amount)`（回傳 false 就 `revert TransferFailed()`，沿用 AbstractPayer 的 error）；`pool.swap(wethIs0 ? 0 : out, wethIs0 ? out : 0, address(this), "")`
8. `emit PositionOpened(token, pool, amount, out)` → Bought

stack too deep 的話把各段拆成 private 函式（via_ir 已開）。

- [ ] **Step 4: 跑測試確認通過**

Run: `forge test --match-contract WingmanExecutorTest -vv`
Expected: 8 passed；`forge test` 全部通過（原本 20 個加這 8 個）

- [ ] **Step 5: Commit**

```bash
git add src/interfaces/IWingmanExecutor.sol src/interfaces/ILaunchpad.sol src/WingmanExecutor.sol src/demo/Launchpad.sol script/DemoConfig.sol test/WingmanExecutor.t.sol test/mocks/MockCallbackProxy.sol
git commit -m "feat: add executor copy-buy callback behind the factory check"
```

---

### Task 2: 池子和代幣檢查（限制 gas 的讀取、NotWethPool、NotLaunched）

**Files:**
- Create: `test/mocks/FakePools.sol`
- Modify: `src/WingmanExecutor.sol`, `test/WingmanExecutor.t.sol`

**Interfaces:**
- Consumes: Task 1 的測試輔助函式
- Produces（`test/mocks/FakePools.sol`）：
  - `GasBurnerPool`：`token0()`、`token1()` 都是無窮迴圈，把拿到的 gas 燒光
  - `MalformedPool`：`token0()` 用 assembly 回傳 0 bytes；`token1()` 回傳 `not(0)`（高位不是 0，不是合法位址）
  - `StoragePool`：`address public token0; address public token1;` 在 constructor 寫入 storage（跟 Uniswap V2 一樣）
  - `MockFactory`：`getPair` mapping 和 `setPair(address a, address b, address pool)`（兩個方向都設）

- [ ] **Step 1: 寫會失敗的測試**

```solidity
function test_skips_poolThatBurnsGas() public {
    IWingmanExecutor.LeaderSwap memory swap = _newSwap(address(new GasBurnerPool()), LEADER_BUY, 0, 0, 1);
    vm.expectEmit(address(executor));
    emit IWingmanExecutor.CallbackHandled(
        swap.eventId, swap.txHash, swap.logIndex, IWingmanExecutor.Status.NotFactoryPool
    );
    vm.prank(address(proxy));
    uint256 gasBefore = gasleft();
    executor.onLeaderSwap{ gas: 1_000_000 }(reactive, swap);
    assertLt(gasBefore - gasleft(), 150_000, "a fake pool cannot burn the callback's gas limit");
}

function test_skips_poolWithMalformedReturnData() public {
    _assertStatus(_deliver(_newSwap(address(new MalformedPool()), LEADER_BUY, 0, 0, 1)), IWingmanExecutor.Status.NotFactoryPool);
}

/// Real Uniswap V2 pairs keep token0/token1 in storage; a cold read must fit the gas cap.
function test_poolReads_fitStorageBasedPool() public {
    MemeToken unlaunched = new MemeToken("X", "X", 1e27);
    StoragePool pool = new StoragePool(address(weth), address(unlaunched));
    MockFactory mockFactory = new MockFactory();
    mockFactory.setPair(address(weth), address(unlaunched), address(pool));
    executor = _deployExecutor(IUniswapV2Factory(address(mockFactory)));
    vm.cool(address(pool));
    // Getting as far as the launchpad check proves both reads succeeded.
    _assertStatus(_deliver(_newSwap(address(pool), LEADER_BUY, 0, 0, 1)), IWingmanExecutor.Status.NotLaunched);
}

function test_skips_poolWithoutWeth() public {
    (address a,) = _launch(POOL_ETH);
    (address b,) = _launch(POOL_ETH);
    address pool = factory.createPair(a, b);
    _assertStatus(_deliver(_newSwap(pool, LEADER_BUY, 0, 0, 1)), IWingmanExecutor.Status.NotWethPool);
}

function test_skips_tokenNotFromLaunchpad() public {
    // Same MemeToken code with a real WETH pool, but issued by someone else.
    MemeToken lookalike = new MemeToken("Meme", "MEME", 1e27);
    address pool = factory.createPair(address(lookalike), address(weth));
    lookalike.transfer(pool, 1e27);
    vm.deal(address(this), POOL_ETH);
    weth.deposit{ value: POOL_ETH }();
    weth.transfer(pool, POOL_ETH);
    IUniswapV2Pair(pool).sync();
    _assertStatus(_deliver(_leaderBuys(address(lookalike), LEADER_BUY)), IWingmanExecutor.Status.NotLaunched);
}

function test_skippedEventStaysHandled() public {
    (address a,) = _launch(POOL_ETH);
    (address b,) = _launch(POOL_ETH);
    IWingmanExecutor.LeaderSwap memory swap = _newSwap(factory.createPair(a, b), LEADER_BUY, 0, 0, 1);
    _assertStatus(_deliver(swap), IWingmanExecutor.Status.NotWethPool);
    _assertStatus(_deliver(swap), IWingmanExecutor.Status.Duplicate);
}
```

- [ ] **Step 2: 跑測試確認失敗**

Run: `forge test --match-contract WingmanExecutorTest`
Expected: 燒 gas 的測試因為 out of gas 失敗；格式錯的測試 revert；NotWethPool、NotLaunched 拿到別的狀態

- [ ] **Step 3: 實作**

- `uint256 private constant POOL_CALL_GAS = 20_000;`（NatSpec 寫上：真的 V2 池子冷讀 storage 約 2,500 gas；上限同時限制假合約回傳超大資料能燒的 gas）
- `function _poolToken(address pool, bytes4 selector) private view returns (address)`：`pool.staticcall{ gas: POOL_CALL_GAS }(abi.encodeWithSelector(selector))`；失敗、長度不是 32、或解成 uint256 後大於 `type(uint160).max` 都回 `address(0)`。不用 try/catch，原因見 spec 的「我做的小決定」
- 讀到 `address(0)` 不用特別處理：`getPair(address(0), x)` 一定不等於 pool → NotFactoryPool
- spec 第 3 步：兩邊都不是 WETH → NotWethPool；第 4 步：`!LAUNCHPAD.isLaunched(token)` → NotLaunched

- [ ] **Step 4: 跑測試確認通過**

Run: `forge test --match-contract WingmanExecutorTest -vv`
Expected: 14 passed

- [ ] **Step 5: Commit**

```bash
git add src/WingmanExecutor.sol test/WingmanExecutor.t.sol test/mocks/FakePools.sol
git commit -m "feat: check the pool and token before copying a buy"
```

---

### Task 3: leader 的交易檢查（NotBuy、LeaderTooSmall、LeaderSold）

**Files:**
- Modify: `src/WingmanExecutor.sol`, `test/WingmanExecutor.t.sol`

**Interfaces:**
- Consumes: Task 1 的 `_swapFor`、`_leaderBuys`、`_deliver`

- [ ] **Step 1: 寫會失敗的測試**

```solidity
function test_skips_swapThatIsNotAPureBuy() public {
    (address token, address pool) = _launch(POOL_ETH);
    _leaderBuys(token, LEADER_BUY); // the leader holds tokens, so only the trade's shape can fail
    // The leader sells: tokens in, WETH out.
    _assertStatus(_deliver(_swapFor(pool, token, 0, 1e24, 0.001 ether, 0)), IWingmanExecutor.Status.NotBuy);
    // WETH and tokens both paid in.
    _assertStatus(_deliver(_swapFor(pool, token, LEADER_BUY, 1e24, 0, 1e24)), IWingmanExecutor.Status.NotBuy);
}

function test_skips_leaderBuyBelowThreshold_butBuysAtIt() public {
    (address a,) = _launch(POOL_ETH);
    (address b,) = _launch(POOL_ETH);
    _assertStatus(_deliver(_leaderBuys(a, 0.001 ether - 1)), IWingmanExecutor.Status.LeaderTooSmall);
    _assertStatus(_deliver(_leaderBuys(b, 0.001 ether)), IWingmanExecutor.Status.Bought);
}

function test_skips_whenLeaderNoLongerHoldsTheBuy() public {
    (address token,) = _launch(POOL_ETH);
    IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
    vm.prank(leader);
    IERC20(token).transfer(makeAddr("elsewhere"), 1); // moving out even one unit counts
    _assertStatus(_deliver(swap), IWingmanExecutor.Status.LeaderSold);
}
```

- [ ] **Step 2: 跑測試確認失敗**

Run: `forge test --match-contract WingmanExecutorTest`
Expected: 三個測試都拿到 Bought（或 swap revert），不是預期的狀態

- [ ] **Step 3: 實作 spec 第 5、6 步**

- 取出 leader 的 `wethIn`、`wethOut`、`tokenIn`、`tokenOut`；不是「`wethIn > 0`、`tokenOut > 0`、`tokenIn == 0`、`wethOut == 0`」→ NotBuy
- `wethIn < minLeaderWeth` → LeaderTooSmall（剛好等於門檻要能買）
- `IERC20(token).balanceOf(swap.leader) < tokenOut` → LeaderSold

- [ ] **Step 4: 跑測試確認通過**

Run: `forge test --match-contract WingmanExecutorTest -vv`
Expected: 17 passed

- [ ] **Step 5: Commit**

```bash
git add src/WingmanExecutor.sol test/WingmanExecutor.t.sol
git commit -m "feat: check the leader's trade before copying it"
```

---

### Task 4: 使用者的限額（Holding、MaxPositions、DailyCap、NoFunds）

**Files:**
- Modify: `src/WingmanExecutor.sol`, `test/WingmanExecutor.t.sol`

**Interfaces:**
- Consumes: Task 1 的 `_setLimits`、`_testLimits`、`_leaderBuys`、`_deliver`

- [ ] **Step 1: 寫會失敗的測試**

```solidity
function test_skips_tokenAlreadyHeld() public {
    (address token,) = _launch(POOL_ETH);
    _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Bought);
    _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.Holding);
}

function test_skips_whenPositionsAreFull() public {
    WingmanExecutor.Limits memory limits = _testLimits();
    limits.maxPositions = 1;
    _setLimits(limits);
    (address a,) = _launch(POOL_ETH);
    (address b,) = _launch(POOL_ETH);
    _assertStatus(_deliver(_leaderBuys(a, LEADER_BUY)), IWingmanExecutor.Status.Bought);
    _assertStatus(_deliver(_leaderBuys(b, LEADER_BUY)), IWingmanExecutor.Status.MaxPositions);
}

function test_skips_overDailyCap_thenNextUtcDayBuys() public {
    WingmanExecutor.Limits memory limits = _testLimits();
    limits.dailyCap = 0.01 ether; // two buys of 0.005
    _setLimits(limits);
    (address a,) = _launch(POOL_ETH);
    (address b,) = _launch(POOL_ETH);
    (address c,) = _launch(POOL_ETH);
    vm.warp(10 days + 23 hours);
    _assertStatus(_deliver(_leaderBuys(a, LEADER_BUY)), IWingmanExecutor.Status.Bought);
    _assertStatus(_deliver(_leaderBuys(b, LEADER_BUY)), IWingmanExecutor.Status.Bought); // exactly at the cap
    _assertStatus(_deliver(_leaderBuys(c, LEADER_BUY)), IWingmanExecutor.Status.DailyCap);
    vm.warp(11 days); // midnight UTC
    _assertStatus(_deliver(_leaderBuys(c, LEADER_BUY)), IWingmanExecutor.Status.Bought);
    assertEq(executor.spentToday(), 0.005 ether);
}

function test_skips_withoutEnoughAllowance_thenBuysAtExactAllowance() public {
    (address a,) = _launch(POOL_ETH);
    (address b,) = _launch(POOL_ETH);
    vm.prank(follower);
    weth.approve(address(executor), 0.005 ether - 1);
    uint256 before = weth.balanceOf(follower);
    _assertStatus(_deliver(_leaderBuys(a, LEADER_BUY)), IWingmanExecutor.Status.NoFunds);
    assertEq(weth.balanceOf(follower), before);
    vm.prank(follower);
    weth.approve(address(executor), 0.005 ether);
    _assertStatus(_deliver(_leaderBuys(b, LEADER_BUY)), IWingmanExecutor.Status.Bought);
}

function test_skips_withoutEnoughWethBalance() public {
    (address a,) = _launch(POOL_ETH);
    uint256 balance = weth.balanceOf(follower); // read first: a call inside the arguments would use up the prank
    vm.prank(follower);
    weth.transfer(makeAddr("cold wallet"), balance - (0.005 ether - 1));
    _assertStatus(_deliver(_leaderBuys(a, LEADER_BUY)), IWingmanExecutor.Status.NoFunds);
}
```

- [ ] **Step 2: 跑測試確認失敗**

Run: `forge test --match-contract WingmanExecutorTest`
Expected: Holding、MaxPositions、DailyCap 拿到 Bought；NoFunds 的兩個因為 transferFrom revert 而失敗

- [ ] **Step 3: 實作 spec 第 7、8、9 步**

- `positionOf[token] != 0` → Holding；`openPositions >= maxPositions` → MaxPositions
- `spent + amount > dailyCap` → DailyCap（`spent` 是今天已花的，換日從 0 算；剛好等於上限要能買）
- `WETH.allowance(OWNER, address(this)) < amount || WETH.balanceOf(OWNER) < amount` → NoFunds

- [ ] **Step 4: 跑測試確認通過**

Run: `forge test --match-contract WingmanExecutorTest -vv`
Expected: 22 passed

- [ ] **Step 5: Commit**

```bash
git add src/WingmanExecutor.sol test/WingmanExecutor.t.sol
git commit -m "feat: enforce the follower's limits on copy buys"
```

---

### Task 5: 價格保護和 demo 數字（PriceDrift、DemoConfig）

**Files:**
- Modify: `src/WingmanExecutor.sol`, `script/DemoConfig.sol`, `test/WingmanExecutor.t.sol`

**Interfaces:**
- Produces（`script/DemoConfig.sol`，每個附一行理由，數字照 spec 的「Demo 數字」）：
  `POOL_ETH = 0.002 ether`、`LEADER_BUY = 0.00005 ether`（池子的 2.5%）、`MAX_PER_TRADE = 0.00004 ether`（2%）、`DAILY_CAP = 0.0004 ether`、`MIN_LEADER_WETH = 0.00003 ether`、`MAX_POSITIONS = 3`、`MAX_DRIFT_BPS = 1000`、`FEE_BPS = 30`（已存在）

- [ ] **Step 1: 寫會失敗的測試**

```solidity
function test_skips_whenPricePumpedPastDrift() public {
    (address token,) = _launch(POOL_ETH);
    IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, LEADER_BUY);
    hoax(market, 0.2 ether);
    router.buy{ value: 0.2 ether }(token); // someone pumps the pool before the callback lands
    uint256 before = weth.balanceOf(follower);
    _assertStatus(_deliver(swap), IWingmanExecutor.Status.PriceDrift);
    assertEq(weth.balanceOf(follower), before);
}

function test_zeroSizedBuy_skipsWithoutReverting() public {
    WingmanExecutor.Limits memory limits = _testLimits();
    limits.maxPerTrade = 0;
    _setLimits(limits);
    (address token,) = _launch(POOL_ETH);
    _assertStatus(_deliver(_leaderBuys(token, LEADER_BUY)), IWingmanExecutor.Status.PriceDrift);
}

/// The demo's real numbers: the leader's buy has already lifted the price when ours lands. This test is where
/// DemoConfig.MAX_DRIFT_BPS comes from: it must clear the demo drift with 500 bps to spare, and a limit just
/// under the demo drift must reject the same buy.
function test_demoNumbers_copyBuyIsBoughtWithRoomToSpare() public {
    WingmanExecutor.Limits memory demo = WingmanExecutor.Limits({
        maxPerTrade: DemoConfig.MAX_PER_TRADE,
        dailyCap: DemoConfig.DAILY_CAP,
        minLeaderWeth: DemoConfig.MIN_LEADER_WETH,
        maxDriftBps: DemoConfig.MAX_DRIFT_BPS,
        maxPositions: DemoConfig.MAX_POSITIONS
    });
    _setLimits(demo);
    (address token,) = _launch(DemoConfig.POOL_ETH);
    IWingmanExecutor.LeaderSwap memory swap = _leaderBuys(token, DemoConfig.LEADER_BUY);
    uint256 leaderTokens = IERC20(token).balanceOf(leader);
    uint256 snapshot = vm.snapshotState();

    vm.expectEmit(address(executor));
    emit IWingmanExecutor.CallbackHandled(swap.eventId, swap.txHash, swap.logIndex, IWingmanExecutor.Status.Bought);
    vm.prank(address(proxy));
    uint256 gasBefore = gasleft();
    executor.onLeaderSwap(reactive, swap);
    console2.log("demo copy-buy callback gas:", gasBefore - gasleft());

    uint256 ourTokens = IERC20(token).balanceOf(address(executor));
    uint256 driftBps =
        DemoConfig.MAX_PER_TRADE * leaderTokens * 10_000 / (DemoConfig.LEADER_BUY * ourTokens) - 10_000;
    console2.log("demo drift bps:", driftBps);
    assertLe(driftBps + 500, DemoConfig.MAX_DRIFT_BPS, "room for one more small trade");

    vm.revertToState(snapshot);
    demo.maxDriftBps = driftBps - 100;
    _setLimits(demo);
    _assertStatus(_deliver(swap), IWingmanExecutor.Status.PriceDrift);
}

/// The reverse case: a leader buy of 10% of the demo pool lifts the price too far to follow at the default limit.
function test_demoNumbers_biggerLeaderBuyIsPriceDrift() public {
    _setLimits(WingmanExecutor.Limits({
        maxPerTrade: DemoConfig.MAX_PER_TRADE,
        dailyCap: DemoConfig.DAILY_CAP,
        minLeaderWeth: DemoConfig.MIN_LEADER_WETH,
        maxDriftBps: DemoConfig.MAX_DRIFT_BPS,
        maxPositions: DemoConfig.MAX_POSITIONS
    }));
    (address token,) = _launch(DemoConfig.POOL_ETH);
    _assertStatus(_deliver(_leaderBuys(token, 4 * DemoConfig.LEADER_BUY)), IWingmanExecutor.Status.PriceDrift);
}
```

- [ ] **Step 2: 跑測試確認失敗**

Run: `forge test --match-contract WingmanExecutorTest`
Expected: 編譯失敗（DemoConfig 缺常數）；補上常數後，PriceDrift 的測試拿到 Bought，單筆上限 0 的測試因為 swap revert（InsufficientOutputAmount）失敗

- [ ] **Step 3: 實作 spec 第 10 步並補齊 DemoConfig**

- `minOut = amount * tokenOut * BPS / (wethIn * (BPS + maxDriftBps))`；`out == 0 || out < minOut` → PriceDrift
- DemoConfig 照 Interfaces 補齊。跑一次 `forge test --match-test test_demoNumbers -vv`，log 的偏離應該約 449 bps（spec 的估算）；差超過 50 bps 就停下來回報，不要改數字湊答案。把 log 出來的偏離值和回調 gas 寫進 `MAX_DRIFT_BPS` 的註解

- [ ] **Step 4: 跑測試確認通過**

Run: `forge test --match-contract WingmanExecutorTest -vv`
Expected: 26 passed，log 印出 demo 的回調 gas 和偏離

- [ ] **Step 5: Commit**

```bash
git add src/WingmanExecutor.sol script/DemoConfig.sol test/WingmanExecutor.t.sol
git commit -m "feat: guard copy buys against price drift and pin the demo numbers"
```

---

### Task 6: 費用管理和收尾（withdrawEth、coverDebt、文件、勾掉進度）

**Files:**
- Modify: `src/WingmanExecutor.sol`, `test/WingmanExecutor.t.sol`, `CLAUDE.md`

**Interfaces:**
- Produces: `function withdrawEth(uint256 amount) external`（onlyOwner，`_pay(payable(OWNER), amount)`）；`function coverDebt() external`（任何人都能呼叫，`_coverDebt()`）

- [ ] **Step 1: 寫會失敗的測試**

```solidity
function test_withdrawEth_onlyOwner_onlyToOwner() public {
    vm.deal(address(this), 1 ether);
    (bool ok,) = payable(address(executor)).call{ value: 1 ether }(""); // anyone can top up the fee balance
    assertTrue(ok);
    vm.prank(makeAddr("stranger"));
    vm.expectRevert(WingmanExecutor.NotOwner.selector);
    executor.withdrawEth(1 ether);
    uint256 before = follower.balance;
    vm.prank(follower);
    executor.withdrawEth(0.4 ether);
    assertEq(follower.balance, before + 0.4 ether);
    assertEq(address(executor).balance, 0.6 ether);
}

function test_coverDebt_paysOnlyTheCallbackProxy() public {
    vm.deal(address(executor), 1 ether);
    proxy.setDebt(0.1 ether);
    vm.prank(makeAddr("anyone"));
    executor.coverDebt();
    assertEq(address(proxy).balance, 0.1 ether);
    assertEq(address(executor).balance, 0.9 ether);
}

function test_pay_onlyByTheCallbackProxy() public {
    vm.deal(address(executor), 1 ether);
    address stranger = makeAddr("stranger");
    vm.prank(stranger);
    vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, stranger, address(proxy)));
    executor.pay(0.1 ether);
    vm.prank(address(proxy));
    executor.pay(0.05 ether);
    assertEq(address(proxy).balance, 0.05 ether);
}
```

- [ ] **Step 2: 跑測試確認失敗**

Run: `forge test --match-contract WingmanExecutorTest`
Expected: 編譯失敗（`withdrawEth`、`coverDebt` 不存在）

- [ ] **Step 3: 實作兩個函式，更新 CLAUDE.md**

- 目錄地圖：`interfaces/ILaunchpad.sol`（白名單發射平台的 isLaunched）、`script/DemoConfig.sol`（demo 的金額和限額，測試和部署腳本共用）、`test/WingmanExecutor.t.sol`（executor 的單元測試）；mocks 的說明補「假 callback proxy、假池子」
- 進度：勾掉「executor 買進」；「Reactive 訂閱 Swap、請求回調」那行補上「回調 gasLimit 參考 test_demoNumbers 印出的 gas」

- [ ] **Step 4: 全部驗證**

Run: `forge fmt && forge build && forge test`
Expected: 沒有新的 lint 提示；49 個測試全過（原本 20 + executor 29）

- [ ] **Step 5: Commit**

```bash
git add src/WingmanExecutor.sol test/WingmanExecutor.t.sol CLAUDE.md
git commit -m "feat: add executor fee withdrawal and debt cover"
```
