// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {DeployGame} from "../scripts/DeployGame.s.sol";
import {DeployBeta} from "../scripts/DeployBeta.s.sol";
import {TimbSwapFactory} from "../contracts/TimbSwapFactory.sol";
import {TimbSwapRouter} from "../contracts/TimbSwapRouter.sol";
import {TimbAirdropDistributor} from "../contracts/TimbAirdropDistributor.sol";
import {TimbPrize} from "../contracts/TimbPrize.sol";
import {GameRegistry} from "../contracts/GameRegistry.sol";
import {GasFaucet} from "../contracts/GasFaucet.sol";
import {TimbTreasury} from "../contracts/TimbTreasury.sol";

contract RehearsalERC20 is ERC20 {
    constructor(string memory n) ERC20(n, n) { _mint(msg.sender, 1e30); }
}

contract RehearsalWETH is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}
    function deposit() external payable { _mint(msg.sender, msg.value); }
    function withdraw(uint256 a) external { _burn(msg.sender, a); payable(msg.sender).transfer(a); }
}

contract RehearsalCoordinator {
    uint256 public n;
    struct RandomWordsRequest { bytes32 keyHash; uint256 subId; uint16 c; uint32 g; uint32 w; bytes x; }
    function requestRandomWords(RandomWordsRequest calldata) external returns (uint256) { return ++n; }
}

/**
 * @title DeployBeta rehearsal
 * @notice Rebuilds the current mainnet shape locally — Phase 1 (factory +
 *         router), Phase 2 (DeployGame, never started) and the live airdrop
 *         distributor — then runs DeployBeta on top and checks the result.
 *         Stands in for a fork simulation, which needs an Arbitrum One RPC.
 *         DeployBeta deploys every player-facing contract fresh (audit scope
 *         P0), so the checks are that nothing new points at a Phase-1 or
 *         Phase-2 contract and that the Phase-1 router is paused.
 */
contract DeployBetaRehearsalTest is Test {
    uint256 constant KEY = 0xB0B;
    address deployer;
    address constant SAFE = address(0x5AFE);
    address constant DISPATCHER = address(0xD15);

    DeployGame game;
    TimbSwapRouter router;
    TimbSwapFactory factory;
    TimbAirdropDistributor airdrop;
    RehearsalWETH weth;
    RehearsalERC20 usdc; RehearsalERC20 wbtc; RehearsalERC20 arb; RehearsalERC20 link;   // TS-052 nudge pairs

    function setUp() public {
        deployer = vm.addr(KEY);
        vm.deal(deployer, 100 ether);
        weth = new RehearsalWETH();
        RehearsalCoordinator coord = new RehearsalCoordinator();

        // Phase 1 — DeployCore equivalent.
        vm.startPrank(deployer);
        factory = new TimbSwapFactory(SAFE);
        router = new TimbSwapRouter(address(factory), SAFE, address(0), address(0), address(weth));
        factory.setRouter(address(router));
        vm.stopPrank();

        // Phase 2 — the real DeployGame script, as run on 2026-09-11.
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(KEY));
        vm.setEnv("FACTORY_ADDRESS", vm.toString(address(factory)));
        vm.setEnv("ROUTER_ADDRESS", vm.toString(address(router)));
        vm.setEnv("TREASURY_ADDRESS", vm.toString(SAFE));
        vm.setEnv("PROTOCOL_SINK_ADDRESS", vm.toString(SAFE));
        vm.setEnv("WETH_ADDRESS", vm.toString(address(weth)));
        vm.setEnv("VRF_COORDINATOR", vm.toString(address(coord)));
        vm.setEnv("VRF_KEY_HASH", vm.toString(bytes32(uint256(1))));
        vm.setEnv("VRF_SUB_ID", "7");
        vm.setEnv("VRF_EXTRA_ARGS", "0x");
        vm.setEnv("PUBLIC_NUDGE_FLOOR", "40"); // test value; the real floor stays out of the repo
        vm.setEnv("GOV_MULTISIG", vm.toString(SAFE));
        vm.setEnv("ENTRY_COST_TIMBS", "1000000000000000000");
        vm.setEnv("INITIAL_SUPPLY", "100000000000000000000000000");
        vm.setEnv("REWARD_RATE_PER_SEC", "1");
        vm.setEnv("FARM_REWARD_RATE", "1");
        vm.setEnv("PROPOSAL_THRESHOLD", "1");
        vm.setEnv("QUORUM_BPS", "400");
        vm.setEnv("VOTING_PERIOD", "86400");
        vm.setEnv("VOTING_DELAY", "1");
        vm.setEnv("TIMBS_ENTRY_FLOOR", "500000000000000000000");
        vm.setEnv("TIMBS_STEP", "100000000000000000000");
        game = new DeployGame();
        game.run();

        // Live airdrop distributor: on mainnet the Safe owns it and the deployer
        // is only the guardian (fast pause). Model that: this test contract
        // stands in for the Safe as owner; the deployer gets the guardian role.
        airdrop = new TimbAirdropDistributor(address(game.timbs()), 1e18, 10_000e18, 10_000e18);
        airdrop.setGuardian(deployer);

        // DeployBeta inputs.
        vm.setEnv("TIMBS_TOKEN_ADDR", vm.toString(address(game.timbs())));
        vm.setEnv("PROTOCOL_SINK_ADDR", vm.toString(SAFE));
        vm.setEnv("ROUTER_ADDR", vm.toString(address(router)));
        vm.setEnv("STAKING_ADDR", vm.toString(address(game.staking())));
        vm.setEnv("WETH_ADDR", vm.toString(address(weth)));
        usdc = new RehearsalERC20("USDC"); wbtc = new RehearsalERC20("WBTC"); arb = new RehearsalERC20("ARB");
        link = new RehearsalERC20("LINK");
        vm.setEnv("USDC_ADDR", vm.toString(address(usdc)));
        vm.setEnv("WBTC_ADDR", vm.toString(address(wbtc)));
        vm.setEnv("ARB_ADDR",  vm.toString(address(arb)));
        vm.setEnv("LINK_ADDR", vm.toString(address(link)));
        vm.setEnv("AIRDROP_ADDR", vm.toString(address(airdrop)));
        vm.setEnv("FAUCET_DISPATCHER", vm.toString(DISPATCHER));
        vm.setEnv("EXPECT_OLD_PRIZE", vm.toString(address(game.timbPrize())));
        vm.setEnv("OLD_PRIZE_ESCROW_ADDR", vm.toString(address(game.prizeEscrow())));
        vm.setEnv("OLD_YIELD_VAULT_ADDR", vm.toString(address(game.yieldVault())));
        vm.setEnv("ACK_LEFT_BEHIND_WEI", "0");
    }

    // One test, run sequentially: vm.setEnv is process-wide and Foundry runs
    // test functions in parallel, so a second test overriding the env would
    // race this one.
    function test_BetaDeploy() public {
        // 1. ETH left in the old vault stops the run until the operator
        //    acknowledges the exact amount.
        game.yieldVault().fund{value: 0.25 ether}();
        DeployBeta unacked = new DeployBeta();
        vm.expectRevert(bytes("PRE-FLIGHT: the old escrow/vault hold ETH the new game will not use; set ACK_LEFT_BEHIND_WEI to that total to proceed"));
        unacked.run();
        vm.setEnv("ACK_LEFT_BEHIND_WEI", "250000000000000000");

        // 1b. A key leaked in the 22 Oct Railway incident in any role stops the run.
        vm.setEnv("FAUCET_DISPATCHER", vm.toString(address(0x490Ae1eC3452c32dA2643715bd310F1eBC87c652)));
        DeployBeta leakedDispatcher = new DeployBeta();
        vm.expectRevert(bytes("PRE-FLIGHT: a role is the leaked faucet dispatcher key"));
        leakedDispatcher.run();
        vm.setEnv("FAUCET_DISPATCHER", vm.toString(DISPATCHER));
        vm.setEnv("SETTLER_ADDR", vm.toString(address(0x42536623b503D4926DfAF6173B0357b7DfD19800)));
        DeployBeta leakedDeployer = new DeployBeta();
        vm.expectRevert(bytes("PRE-FLIGHT: a role is the leaked deployer key"));
        leakedDeployer.run();
        vm.setEnv("SETTLER_ADDR", vm.toString(address(0)));

        // 2. It deploys and wires everything. The game fixture set TIMBS
        //    pricing env for itself; give the beta its own values.
        vm.setEnv("TIMBS_ENTRY_FLOOR", "100000000000000000000");
        vm.setEnv("TIMBS_STEP", "10000000000000000000");
        DeployBeta beta = new DeployBeta();
        beta.run();
        DeployBeta.Deployed memory d = beta.deployedContracts();

        // Every P0 contract is new: nothing points at a Phase-1/2 contract.
        assertTrue(address(d.escrow)   != address(game.prizeEscrow()),      "new escrow");
        assertTrue(address(d.eligible) != address(game.eligibleRegistry()), "new eligible registry");
        assertTrue(address(d.vault)    != address(game.yieldVault()),       "new yield vault");
        assertTrue(address(d.factory)  != address(factory),                 "new factory");
        assertTrue(address(d.router)   != address(router),                  "new router");
        assertTrue(address(d.registry) != address(game.gameRegistry()),     "new registry");
        assertTrue(address(d.prize)    != address(game.timbPrize()),        "new prize");

        // Phase 1 + 2 left in place; only the old router is paused.
        assertTrue(router.paused(), "old router paused");
        assertEq(factory.router(), address(router), "old factory untouched");
        assertEq(game.prizeEscrow().timbPrize(), address(game.timbPrize()), "old escrow untouched");
        assertEq(address(game.yieldVault()).balance, 0.25 ether, "old vault balance left behind, as acknowledged");

        // DEX: new factory, router and treasury wired to each other.
        TimbSwapRouter newRouter = d.router;
        assertEq(newRouter.factory(), address(d.factory), "router -> new factory");
        assertEq(d.factory.router(), address(newRouter), "factory -> new router");
        assertEq(d.factory.feeTo(), address(d.treasury), "pool protocol share -> new treasury");
        assertEq(d.factory.timbsToken(), address(game.timbs()), "factory knows TIMBS");
        assertEq(newRouter.treasury(), address(d.treasury), "router fee -> new treasury");
        assertEq(d.treasury.router(), address(newRouter), "treasury -> new router");
        assertEq(d.treasury.prizeEscrow(), address(d.escrow), "treasury -> new escrow");
        assertTrue(d.treasury.authorisedFeeSenders(address(d.escrow)), "treasury counts the escrow's cut");
        assertEq(d.treasury.timbsEthPair(), address(0), "no TIMBS/WETH pair before the TIMBS launch");
        assertEq(newRouter.protocolFeeBps(), 0, "router fee 0: all-in 0.30%");
        assertEq(newRouter.minNudgeAmountIn(address(weth)), newRouter.DEFAULT_WETH_NUDGE_FLOOR(), "WETH nudge floor");
        assertEq(newRouter.swapNudgeWeight(), router.swapNudgeWeight(), "nudge weight carried over");

        // TS-052: exactly the four beta pairs, created empty on the new factory.
        assertEq(d.factory.allPairsLength(), 4, "four pairs on the new factory");
        address[4] memory pairs = [
            d.factory.getPairAddress(address(weth), address(usdc)),
            d.factory.getPairAddress(address(wbtc), address(weth)),
            d.factory.getPairAddress(address(arb),  address(weth)),
            d.factory.getPairAddress(address(link), address(weth))
        ];
        for (uint256 i; i < 4; i++) {
            assertTrue(pairs[i] != address(0), "beta pair created");
            assertTrue(newRouter.nudgePairs(pairs[i]), "beta pair designated");
            assertEq(IERC20(pairs[i]).totalSupply(), 0, "beta pair starts empty");
        }
        assertFalse(newRouter.nudgePairs(game.timbsEthPair()), "TIMBS/WETH waits for TIMBS launch");

        // TS-055: free nudges are ticket-backed in the beta.
        assertEq(newRouter.ticketNudgesPerSeg(), 10, "10 per ticket per segment");
        assertEq(newRouter.publicNudgesPerWallet(), 3, "3 public per wallet");
        assertEq(newRouter.perTicketPublicNudges(), 10, "+10 public per live ticket");
        assertEq(newRouter.freeNudgesRemaining(address(0xBEEF)), 3, "fresh wallet: public share");

        // Game.
        TimbPrize prize = d.prize;
        assertEq(newRouter.timbPrize(), address(prize), "new router -> new prize");
        assertEq(prize.router(), address(newRouter), "prize accepts the new router's nudges");
        assertEq(d.escrow.timbPrize(), address(prize), "escrow -> new prize");
        assertEq(prize.prizeEscrow(), address(d.escrow), "prize -> new escrow");
        assertEq(prize.eligibleRegistry(), address(d.eligible), "prize -> new eligible registry");
        assertTrue(d.eligible.isEligible(address(weth)) && d.eligible.isEligible(address(game.timbs())), "eligible: TIMBS + WETH");
        assertTrue(d.eligible.registeredConsumers(address(prize)) && d.eligible.registeredConsumers(address(newRouter)), "eligible consumers");
        GameRegistry reg = d.registry;
        assertEq(prize.gameRegistry(), address(reg));
        assertEq(reg.timbPrize(), address(prize));
        assertFalse(reg.timbsEntryEnabled());
        assertEq(reg.maxExtraRounds(), 6);
        assertEq(reg.lapsePotBps(), 10_000);
        assertEq(reg.refundWindowRounds(), 12, "refund window: beta default, 12 rounds (fix list 70)");
        assertEq(reg.pendingRefundWindowRounds(), 0);
        assertEq(prize.protocolCutBps(), 0, "no round cut: everything to the pot (PROTOCOL_CUT_BPS default)");
        assertEq(reg.TIMBS_ENTRY_FLOOR(), 100e18, "TIMBS entry floor 100");
        assertEq(reg.TIMBS_STEP(), 10e18, "TIMBS step +10 per active entry");
        assertEq(d.vault.gameRegistry(), address(reg), "vault weighs the new registry");
        assertEq(d.vault.timbPrize(), address(prize), "vault accrues to the new prize");
        assertEq(prize.yieldVault(), address(d.vault));
        assertEq(reg.yieldVault(), address(d.vault));
        assertEq(d.vault.ratePerSecond1e18(), uint256(10_000) * 1e18 / 10_000 / 365 days,
            "vault rate: 10% a year on a 0.001 ETH ticket (YIELD_APR_BPS default)");
        assertEq(d.faucet.dispatcher(), DISPATCHER);
        assertEq(address(d.faucet.registry()), address(reg), "faucet reads the new registry");
        assertTrue(airdrop.paused(), "airdrop paused");
        assertFalse(prize.gameStarted(), "startGame left to the runbook");

        // Everything new is owned by the deployer (handoff deferred to TIMBS launch).
        assertEq(d.escrow.owner(), deployer);
        assertEq(d.factory.owner(), deployer);
        assertEq(d.eligible.owner(), deployer);
        assertEq(d.vault.owner(), deployer);
        assertEq(newRouter.owner(), deployer);
    }
}
