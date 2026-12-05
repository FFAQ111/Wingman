// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { DeployMarket } from "../script/01_DeployMarket.s.sol";
import { DeployReactive } from "../script/02_DeployReactive.s.sol";
import { DeployExecutor } from "../script/03_DeployExecutor.s.sol";
import { SetExecutor } from "../script/04_SetExecutor.s.sol";
import { Launch } from "../script/05_Launch.s.sol";
import { LeaderBuy } from "../script/06_LeaderBuy.s.sol";
import { LeaderSell } from "../script/07_LeaderSell.s.sol";
import { MarketPump } from "../script/08_MarketPump.s.sol";
import { Config } from "../script/Config.sol";
import { DemoConfig } from "../script/DemoConfig.sol";
import { WingmanExecutor } from "../src/WingmanExecutor.sol";
import { WingmanReactive } from "../src/WingmanReactive.sol";
import { Launchpad } from "../src/demo/Launchpad.sol";
import { V2Factory } from "../src/demo/V2Factory.sol";
import { V2Router } from "../src/demo/V2Router.sol";
import { IWingmanExecutor } from "../src/interfaces/IWingmanExecutor.sol";

/// @notice Runs the deploy scripts in order on a fork of each testnet, the way the follower, market and leader run
///         them, with every role played by forge's default sender. The fork tests skip unless run with
///         `--fork-url base_sepolia` or `--fork-url lasna`. Scripts read addresses from the environment, which every
///         test shares and forge runs tests in parallel, so all steps that set it live in one test per chain.
contract DeployScriptsTest is Test {
    string internal constant BASE_ONLY = "run with --rpc-url base_sepolia";
    string internal constant LASNA_ONLY = "run with --rpc-url lasna";

    /// Each script checks its chain before reading anything or broadcasting.
    function test_scripts_refuseTheWrongChain() public {
        vm.skip(block.chainid == Config.BASE_SEPOLIA_CHAIN_ID || block.chainid == Config.LASNA_CHAIN_ID);
        DeployMarket deployMarket = new DeployMarket();
        DeployReactive deployReactive = new DeployReactive();
        DeployExecutor deployExecutor = new DeployExecutor();
        SetExecutor setExecutor = new SetExecutor();
        Launch launch = new Launch();
        LeaderBuy leaderBuy = new LeaderBuy();
        LeaderSell leaderSell = new LeaderSell();
        MarketPump marketPump = new MarketPump();

        vm.expectRevert(bytes(BASE_ONLY));
        deployMarket.run();
        vm.expectRevert(bytes(LASNA_ONLY));
        deployReactive.run();
        vm.expectRevert(bytes(BASE_ONLY));
        deployExecutor.run();
        vm.expectRevert(bytes(LASNA_ONLY));
        setExecutor.run();
        vm.expectRevert(bytes(BASE_ONLY));
        launch.run();
        vm.expectRevert(bytes(BASE_ONLY));
        leaderBuy.run();
        vm.expectRevert(bytes(BASE_ONLY));
        leaderSell.run();
        vm.expectRevert(bytes(BASE_ONLY));
        marketPump.run();
    }

    /// 01 -> 03 -> 05 -> 06 -> 07, then 05 -> 06 -> 08, on Base Sepolia, with a stand-in WingmanReactive address: the
    /// executor is wired to what the earlier steps deployed, 06 broadcasts only a buy whose copy the executor would
    /// make, 07 only a sell whose exit the executor would make, and 08 only a pump whose take profit it would make.
    function test_baseSepoliaSteps_rehearseTheCopyBuyExitAndTakeProfit() public {
        vm.skip(block.chainid != Config.BASE_SEPOLIA_CHAIN_ID);
        vm.deal(DEFAULT_SENDER, 1 ether);
        address reactive = makeAddr("reactive");
        vm.setEnv("LEADER", vm.toString(DEFAULT_SENDER));
        vm.setEnv("REACTIVE", vm.toString(reactive));

        (V2Factory factory, Launchpad launchpad, V2Router router) = new DeployMarket().run();
        vm.setEnv("FACTORY", vm.toString(address(factory)));
        vm.setEnv("LAUNCHPAD", vm.toString(address(launchpad)));
        vm.setEnv("ROUTER", vm.toString(address(router)));
        WingmanExecutor executor = new DeployExecutor().run();
        // What step 03 sets up, checked before the rehearsal's copy buy spends part of the allowance.
        assertEq(executor.OWNER(), DEFAULT_SENDER);
        assertEq(executor._CALLBACK_SENDER(), reactive);
        assertEq(address(executor.FACTORY()), address(factory));
        assertEq(address(executor.LAUNCHPAD()), address(launchpad));
        assertEq(address(executor.WETH()), Config.BASE_SEPOLIA_WETH);
        assertEq(address(executor._SERVICE_PROVIDER()), Config.BASE_SEPOLIA_CALLBACK_PROXY);
        assertEq(address(executor).balance, DemoConfig.EXECUTOR_FUNDING);
        assertEq(IERC20(Config.BASE_SEPOLIA_WETH).allowance(DEFAULT_SENDER, address(executor)), DemoConfig.DAILY_CAP);

        vm.setEnv("EXECUTOR", vm.toString(address(executor)));
        (address token,) = new Launch().run();
        vm.setEnv("TOKEN", vm.toString(token));
        LeaderBuy leaderBuy = new LeaderBuy();
        (IWingmanExecutor.Status status, uint256 callbackGas) = leaderBuy.run();

        assertEq(uint256(status), uint256(IWingmanExecutor.Status.Bought));
        (uint256 held,,) = executor.positionOf(token);
        assertGt(held, 0);
        emit log_named_uint("callback gas on the fork", callbackGas);

        // The same token again: the executor already holds it, so the copy would be skipped.
        vm.expectRevert(bytes("rehearsal: copy buy would be Holding"));
        leaderBuy.run();

        // Run by an account other than the leader: WingmanReactive would never see the buy.
        vm.setEnv("LEADER", vm.toString(makeAddr("someoneElse")));
        vm.expectRevert(bytes("rehearsal: this buy does not pay LEADER; run it with --account leader"));
        leaderBuy.run();

        // Step 07 by an account other than the leader: WingmanReactive would never see that sell.
        LeaderSell leaderSell = new LeaderSell();
        vm.expectRevert(bytes("rehearsal: this sell is not from LEADER; run it with --account leader"));
        leaderSell.run();

        vm.setEnv("LEADER", vm.toString(DEFAULT_SENDER));
        uint256 ownerWeth = IERC20(Config.BASE_SEPOLIA_WETH).balanceOf(DEFAULT_SENDER);
        (IWingmanExecutor.Status exitStatus, uint256 exitGas) = leaderSell.run();
        assertEq(uint256(exitStatus), uint256(IWingmanExecutor.Status.Exited));
        (uint256 left,,) = executor.positionOf(token);
        assertEq(left, 0, "the position is closed");
        assertGt(IERC20(Config.BASE_SEPOLIA_WETH).balanceOf(DEFAULT_SENDER), ownerWeth, "the owner got the WETH");
        emit log_named_uint("exit callback gas on the fork", exitGas);

        // A second run, ending at take profit instead.
        (address second,) = new Launch().run();
        vm.setEnv("TOKEN", vm.toString(second));
        (status,) = leaderBuy.run();
        assertEq(uint256(status), uint256(IWingmanExecutor.Status.Bought));

        // Step 08 run by the leader: its buy would be copied (Holding), so the script refuses.
        MarketPump marketPump = new MarketPump();
        vm.expectRevert(
            bytes("rehearsal: this buy pays LEADER, which the executor would copy; run it with --account market")
        );
        marketPump.run();

        vm.setEnv("LEADER", vm.toString(makeAddr("leader")));
        ownerWeth = IERC20(Config.BASE_SEPOLIA_WETH).balanceOf(DEFAULT_SENDER);
        (IWingmanExecutor.Status pumpStatus, uint256 pumpGas) = marketPump.run();
        assertEq(uint256(pumpStatus), uint256(IWingmanExecutor.Status.Exited));
        (uint256 heldAfter,,) = executor.positionOf(second);
        assertEq(heldAfter, 0, "the position is closed");
        assertGt(
            IERC20(Config.BASE_SEPOLIA_WETH).balanceOf(DEFAULT_SENDER) - ownerWeth,
            DemoConfig.MAX_PER_TRADE,
            "back with more than the copy cost"
        );
        emit log_named_uint("take-profit callback gas on the fork", pumpGas);
    }

    /// 02 -> 04 on Lasna, with a stand-in executor address.
    function test_lasnaSteps_deployAndSetExecutor() public {
        vm.skip(block.chainid != Config.LASNA_CHAIN_ID);
        vm.deal(DEFAULT_SENDER, 2 ether);
        address leader = makeAddr("leader");
        address executor = makeAddr("executor");
        vm.setEnv("LEADER", vm.toString(leader));

        WingmanReactive reactive = new DeployReactive().run();
        vm.setEnv("REACTIVE", vm.toString(address(reactive)));
        vm.setEnv("EXECUTOR", vm.toString(executor));
        new SetExecutor().run();

        assertEq(reactive.OWNER(), DEFAULT_SENDER);
        assertEq(reactive.LEADER(), leader);
        assertEq(reactive.TRADING_CHAIN_ID(), Config.BASE_SEPOLIA_CHAIN_ID);
        assertEq(reactive.WETH(), Config.BASE_SEPOLIA_WETH);
        assertTrue(reactive.following());
        assertEq(address(reactive).balance, DemoConfig.REACTIVE_FUNDING);
        assertEq(reactive.executor(), executor);
    }
}
