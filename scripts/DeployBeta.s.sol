// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import "forge-std/Script.sol";
import "forge-std/console.sol";

import {TimbPrize} from "../contracts/TimbPrize.sol";
import {VRFEntropy} from "../contracts/VRFEntropy.sol";
import {GameRegistry} from "../contracts/GameRegistry.sol";
import {PrizeEscrow} from "../contracts/PrizeEscrow.sol";
import {TimbSwapRouter} from "../contracts/TimbSwapRouter.sol";
import {TimbSwapFactory} from "../contracts/TimbSwapFactory.sol";
import {EligibleTokenRegistry} from "../contracts/EligibleTokenRegistry.sol";
import {TimbYieldVault} from "../contracts/TimbYieldVault.sol";
import {TimbTreasury} from "../contracts/TimbTreasury.sol";
import {GasFaucet} from "../contracts/GasFaucet.sol";

interface IAirdropPause {
    function setPaused(bool) external;
    function paused() external view returns (bool);
}

/**
 * @title DeployBeta
 * @notice Mainnet (Arbitrum One) ETH-only capped beta — dev-docs/BETA_ETH_ONLY.md.
 *
 *         Every contract a player's funds pass through is deployed fresh from
 *         the audited commit, so the deployed bytecode is the reviewed source
 *         (audit scope P0). The Phase-1 DEX and Phase-2 game deployed on
 *         2026-09-11 predate that source; the Phase-2 game never started, so
 *         nothing is migrated from it:
 *
 *           NEW    PrizeEscrow, TimbTreasury (fee-sender check),
 *                  TimbSwapFactory (fees to the new treasury),
 *                  EligibleTokenRegistry (TIMBS + WETH, as the live one),
 *                  TimbYieldVault, TimbSwapRouter (TS-009 nudge floor,
 *                  TS-052 nudge pairs, TS-055 free nudges),
 *                  GameRegistry (ETH-only switches, entrant cap),
 *                  VRFEntropy (rerequest cap, TS-005), TimbPrize, GasFaucet
 *           NEW    pairs WETH/USDC, WBTC/WETH, ARB/WETH, LINK/WETH on the new factory,
 *                  created empty and designated as nudge pairs. Seed them
 *                  before startGame (nudges only count once the game starts).
 *           PAUSED the Phase-1 router (ROUTER_ADDR); its swap-nudge weight is
 *                  carried over. Old pairs are left as they are, and LPs can
 *                  still remove liquidity from them (removal is never paused).
 *           KEPT   TIMBSToken and TimbStaking (the treasury's constructor
 *                  arguments; neither is used in the beta). The new treasury
 *                  has no TIMBS/WETH pair: it is created on the new factory
 *                  and set with setTimbsEthPair at the TIMBS launch.
 *
 *         Beta values set here: extra rounds free (registry default), max 6
 *         (registry default), TIMBS entries off (registry default), lapsed
 *         principal 100% to the pot, faucet 0.00001 ETH to the wallet + 0.00001
 *         ETH to the pot per claim every 24 h (a gas rebate, decided 2026-10-14)
 *         with the TIMBS leg off, and the
 *         testnet→mainnet TIMB airdrop paused (no TIMBS in circulation before
 *         the audit).
 *
 * Env (.env.beta — never commit; load the key with `read -s`):
 *   DEPLOYER_PRIVATE_KEY     owner of the Phase-1 router (to pause it) and the
 *                            airdrop guardian; owns everything deployed here
 *   TIMBS_TOKEN_ADDR         0x44bc0ab521191e839c3cb5bb20c9d044c8471ea1
 *   PROTOCOL_SINK_ADDR       copy the live value: cast call <OLD_REGISTRY> "protocolSink()(address)"
 *   ROUTER_ADDR              0x4f33df838c0d357c7f1a44ffb5ee0fc49a62b5fe (Phase-1 router; paused here)
 *   STAKING_ADDR             0xed8d6d5fe6eedcd173dbc09ef9b6474e4f155a83 (treasury ctor arg; unfunded in beta)
 *   WETH_ADDR                0x82aF49447D8a07e3bd95BD0d56f35241523fBab1
 *   USDC_ADDR / WBTC_ADDR / ARB_ADDR / LINK_ADDR   the TS-052 nudge pair tokens (each vs WETH;
 *                            copy LINK from Chainlink's docs and check it on Arbiscan)
 *   AIRDROP_ADDR             0x955e5800245164EC4DCd1da9062115bBdA132c83 (paused here; 0 to skip)
 *   SETTLER_ADDR             optional keeper EOA for settleSegment()
 *   FAUCET_DISPATCHER        fresh mainnet hot key (faucet + top-trader keepers)
 *   FAUCET_GUARDIAN          optional fast-pause key
 *   VRF_COORDINATOR / VRF_KEY_HASH / VRF_SUB_ID / VRF_EXTRA_ARGS
 *                            copy from the live Prize VRFEntropy (0x862aa09c…):
 *                            `cast call <OLD_ENTROPY> "extraArgs()(bytes)"` etc.
 *                            Copy them VERBATIM (see GEN3 migration notes), except
 *                            VRF_EXTRA_ARGS: the beta bills VRF in LINK, so it is the
 *                            nativePayment = false blob (beta-preflight.sh checks it).
 *   VRF_CONFIRMATIONS / VRF_CALLBACK_GAS   optional, defaults 3 / 200000
 *   EXPECT_OLD_PRIZE         0x70e7c0c1470a5d79728cd5676940883e981365ed (must not have started)
 *   OLD_PRIZE_ESCROW_ADDR    0xa9355021cef39be7b67fb81a1c91df53fce0dd32 (balance read only)
 *   OLD_YIELD_VAULT_ADDR     0x73a33dbe76908cb2b05055931258878b0ae9b3cc (balance read only)
 *   ACK_LEFT_BEHIND_WEI      optional, default 0: the ETH the old escrow and
 *                            vault hold together. The new game does not use
 *                            it, so the run refuses unless this matches.
 *   Optional overrides (beta defaults shown):
 *   TIMBS_ENTRY_FLOOR=100e18  TIMBS_STEP=10e18    (TIMBS leg is off in the beta; immutable,
 *                                                  so these carry into the TIMBS launch)
 *   PROTOCOL_CUT_BPS=0       (everything collected goes to the pot for now, decided 2026-11-13)
 *   YIELD_APR_BPS=10000      (on the flat 0.0001 ETH weight = 10% a year on a 0.001 ETH ticket;
 *                             yield goes to the pot. Fund the vault after the deploy.)
 *   FAUCET_DRIP_ETH=1e13    FAUCET_POT_ETH=1e13    FAUCET_COOLDOWN=86400
 *   FAUCET_ETH_CAP=1.5e18   (the faucet is self-funded: send its ETH budget to the faucet)
 *   REFUND_WINDOW_ROUNDS=12 (4..24; 12 for the ETH beta and the TIMBS launch, decided 2026-12-15; fix list 70)
 *   Required, kept out of the repo:
 *   PUBLIC_NUDGE_FLOOR       public free-nudge pool floor per segment (FREE_NUDGE_POOL_SPEC)
 *
 * Run (read-only pre-flight, then simulate without --broadcast and read the
 * PRE-FLIGHT block, then broadcast and fill config.mainnet.js from the receipt):
 *   R1=$ARB_RPC sh scripts/beta-preflight.sh
 *   forge script scripts/DeployBeta.s.sol --rpc-url $ARB_RPC -vvvv
 *   forge script scripts/DeployBeta.s.sol --rpc-url $ARB_RPC --broadcast --gas-estimate-multiplier 300
 *   node scripts/fill-beta-config.js --write
 */
contract DeployBeta is Script {
    // Free-nudge allowances for the beta (TS-055, FREE_NUDGE_POOL_SPEC). The
    // public pool's floor is not here: it comes from PUBLIC_NUDGE_FLOOR.
    uint256 internal constant BETA_TICKET_NUDGES     = 10;
    uint256 internal constant BETA_PUBLIC_PER_WALLET = 3;
    uint256 internal constant BETA_PER_TICKET_PUBLIC = 10;

    struct Cfg {
        address timbs; address sink; address oldRouter; address staking; address weth; address airdrop;
        address settler; address dispatcher; address guardian;
        address usdc; address wbtc; address arb; address link;   // TS-052 nudge pairs (each vs WETH)
        address vrfCoord; bytes32 vrfKeyHash; uint256 vrfSubId; bytes vrfExtra;
        uint16 vrfConfs; uint32 vrfCbGas;
        uint256 refundWindow;                      // fix list 70
        uint256 cutBps;                            // protocol cut per settlement
        uint256 nudgeFloor;                        // public free-nudge pool floor
        uint256 yieldAprBps;                       // vault rate on the flat ticket weight
    }

    struct Deployed {
        PrizeEscrow escrow; TimbTreasury treasury; TimbSwapFactory factory;
        EligibleTokenRegistry eligible; TimbYieldVault vault; TimbSwapRouter router;
        GameRegistry registry; VRFEntropy entropy; TimbPrize prize; GasFaucet faucet;
    }

    /// @dev The last run's contracts, for the rehearsal test to inspect.
    Deployed internal deployed;

    function deployedContracts() external view returns (Deployed memory) { return deployed; }

    function run() external {
        uint256 deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        Cfg memory c = _cfg();

        _preflight(c, vm.addr(deployerKey));

        vm.startBroadcast(deployerKey);
        Deployed memory d;
        _deployCore(c, d);
        d.router = _deployRouter(c, d);
        _deployGame(c, d);
        d.faucet = _deployFaucet(c, d);
        TimbSwapRouter old = TimbSwapRouter(payable(c.oldRouter));
        if (!old.paused()) old.pause();
        if (c.airdrop != address(0) && !IAirdropPause(c.airdrop).paused()) {
            IAirdropPause(c.airdrop).setPaused(true);
        }
        vm.stopBroadcast();

        _report(c, d);
        deployed = d;
    }

    function _cfg() internal view returns (Cfg memory c) {
        c.timbs     = vm.envAddress("TIMBS_TOKEN_ADDR");
        c.sink      = vm.envAddress("PROTOCOL_SINK_ADDR");
        c.oldRouter = vm.envAddress("ROUTER_ADDR");
        c.staking   = vm.envAddress("STAKING_ADDR");
        c.weth      = vm.envAddress("WETH_ADDR");
        c.usdc      = vm.envAddress("USDC_ADDR");
        c.wbtc      = vm.envAddress("WBTC_ADDR");
        c.arb       = vm.envAddress("ARB_ADDR");
        c.link      = vm.envAddress("LINK_ADDR");
        c.airdrop   = vm.envOr("AIRDROP_ADDR", address(0));
        c.settler   = vm.envOr("SETTLER_ADDR", address(0));
        c.dispatcher = vm.envAddress("FAUCET_DISPATCHER");
        c.guardian  = vm.envOr("FAUCET_GUARDIAN", address(0));
        c.vrfCoord  = vm.envAddress("VRF_COORDINATOR");
        c.vrfKeyHash = vm.envBytes32("VRF_KEY_HASH");
        c.vrfSubId  = vm.envUint("VRF_SUB_ID");
        c.vrfExtra  = vm.envBytes("VRF_EXTRA_ARGS");
        c.vrfConfs  = uint16(vm.envOr("VRF_CONFIRMATIONS", uint256(3)));
        c.vrfCbGas  = uint32(vm.envOr("VRF_CALLBACK_GAS", uint256(200_000)));
        c.refundWindow = vm.envOr("REFUND_WINDOW_ROUNDS", uint256(12));
        // Beta: no cut. Everything collected goes to the pot for now (decided
        // 2026-11-13; was 0.5%). The contract default is 2%, at most 10%.
        c.cutBps    = vm.envOr("PROTOCOL_CUT_BPS", uint256(0));
        require(c.cutBps <= 1_000, "PROTOCOL_CUT_BPS above the 10% cap");
        // TS-055: free nudges are ticket-backed. The public pool's floor is not
        // published, so it comes from the operator's env, never a default here.
        c.nudgeFloor = vm.envUint("PUBLIC_NUDGE_FLOOR");
        require(c.nudgeFloor > 0, "PUBLIC_NUDGE_FLOOR must be set");
        // Vault rate on the flat 0.0001 ETH weight per ticket: 10_000 = 10% a
        // year on a 0.001 ETH ticket (decided 2026-11-14). Yield goes to the pot.
        c.yieldAprBps = vm.envOr("YIELD_APR_BPS", uint256(10_000));
        require(c.yieldAprBps <= 50_000, "YIELD_APR_BPS above 50% on a 0.001 ETH ticket");
    }

    /// @dev Escrow, treasury, factory, eligible registry and yield vault. The
    ///      treasury is authorised at construction for the escrow's round cut;
    ///      the factory mints the pools' 0.05% protocol share as LP to it.
    function _deployCore(Cfg memory c, Deployed memory d) internal {
        d.escrow   = new PrizeEscrow();
        // No TIMBS/WETH pair in the beta: buybacks stay off until the TIMBS
        // launch creates the pair on this factory and calls setTimbsEthPair.
        d.treasury = new TimbTreasury(c.timbs, c.staking, address(d.escrow), address(0), c.weth);
        d.factory  = new TimbSwapFactory(address(d.treasury));
        d.factory.setTimbsToken(c.timbs);
        // Same eligible set as the Phase-2 registry: TIMBS + WETH (native ETH).
        address[] memory initial = new address[](2);
        initial[0] = c.timbs;
        initial[1] = c.weth;
        d.eligible = new EligibleTokenRegistry(initial);
        d.vault    = new TimbYieldVault();
    }

    /// @dev Registry + entropy + prize, wired to each other and to the new
    ///      router, escrow, eligible registry and yield vault.
    function _deployGame(Cfg memory c, Deployed memory d) internal {
        d.registry = new GameRegistry(
            c.timbs, c.sink, address(0),
            vm.envOr("TIMBS_ENTRY_FLOOR", uint256(100e18)), // decided 2026-11-13
            vm.envOr("TIMBS_STEP", uint256(10e18))
        );
        d.entropy = new VRFEntropy(c.vrfCoord, c.vrfKeyHash, c.vrfSubId, c.vrfConfs, c.vrfCbGas, c.vrfExtra);
        d.prize   = new TimbPrize(address(d.escrow), address(d.registry), address(d.router));

        d.registry.setTimbPrize(address(d.prize));
        d.registry.setYieldVault(address(d.vault));
        // Beta: lapsed ETH principal goes 100% to the pot (default 70/30).
        d.registry.setLapsePotBps(10_000);
        // Fix list 70: the refund window applies at once on a registry with no
        // tickets; after the first ticket it can only change at the next game.
        if (c.refundWindow != d.registry.refundWindowRounds()) d.registry.setRefundWindowRounds(c.refundWindow);
        // Beta defaults already in the registry: timbsEntryEnabled=false,
        // extraRoundCostTimbs=0, maxExtraRounds=6, maxEntrantsPerString=100,
        // allowRepeatedChars=false. Asserted in _report.

        d.entropy.setBoard(address(d.prize));
        d.prize.setEntropy(address(d.entropy));
        d.prize.setEligibleRegistry(address(d.eligible));
        d.prize.setYieldVault(address(d.vault));
        if (c.cutBps != d.prize.protocolCutBps()) d.prize.setProtocolCutBps(c.cutBps);
        if (c.settler != address(0)) d.prize.setSettler(c.settler);

        d.escrow.setTimbPrize(address(d.prize));
        d.router.setTimbPrize(address(d.prize));
        d.eligible.registerConsumer(address(d.prize));
        // The vault needs BOTH directions: register()/remove() are
        // onlyGameRegistry and harvest() is onlyTimbPrize.
        d.vault.setGameRegistry(address(d.registry));
        d.vault.setTimbPrize(address(d.prize));
        d.vault.setYieldAPRBps(c.yieldAprBps);
    }

    /// @dev New router on the new factory (TS-009: swap nudges need a minimum
    ///      input). The Phase-1 router's swap-nudge weight is copied. Free
    ///      nudges are ticket-backed (TS-055). WETH/ETH gets the default 0.001
    ///      ETH floor; any other token earns no nudges until
    ///      setMinNudgeAmountIn is called for it.
    function _deployRouter(Cfg memory c, Deployed memory d) internal returns (TimbSwapRouter r) {
        TimbSwapRouter old = TimbSwapRouter(payable(c.oldRouter));
        r = new TimbSwapRouter(address(d.factory), address(d.treasury), address(d.eligible), address(0), c.weth);
        if (r.swapNudgeWeight() != old.swapNudgeWeight())       r.setSwapNudgeWeight(old.swapNudgeWeight());
        // TS-055: a per-address cap gave N wallets N allowances for gas alone.
        // Free nudges are now ticket-backed: 10 per segment for a wallet with a
        // ticket in play; 3 per wallet from a public pool of floor + 10 per live
        // ticket for everyone else (FREE_NUDGE_POOL_SPEC, decided 2026-11-14).
        r.setFreeNudgeConfig(BETA_TICKET_NUDGES, BETA_PUBLIC_PER_WALLET, c.nudgeFloor, BETA_PER_TICKET_PUBLIC);
        // TS-052: swaps earn nudges only through designated pairs. Beta list:
        // WETH/USDC, WBTC/WETH, ARB/WETH, LINK/WETH, created here on the new factory.
        // They start empty and are seeded before startGame; nudges cannot count
        // before then (TimbPrize.nudgeScroll is whenGameStarted). TIMBS/WETH is
        // added at TIMBS launch.
        _designateNudgePair(r, d.factory, c.weth, c.usdc);
        _designateNudgePair(r, d.factory, c.wbtc, c.weth);
        _designateNudgePair(r, d.factory, c.arb,  c.weth);
        // LINK/WETH (owner, 18 Dec): the team buys the LINK that pays for VRF here.
        _designateNudgePair(r, d.factory, c.link, c.weth);
        d.treasury.setRouter(address(r));
        d.factory.setRouter(address(r));
        d.eligible.registerConsumer(address(r));
    }

    function _designateNudgePair(TimbSwapRouter r, TimbSwapFactory f, address a, address b) internal {
        address pair = f.createPair(a, b);
        r.setNudgePair(pair, true);
    }

    function _deployFaucet(Cfg memory c, Deployed memory d) internal returns (GasFaucet f) {
        uint256 ethCap = vm.envOr("FAUCET_ETH_CAP", uint256(1.5e18));
        f = new GasFaucet(
            c.timbs, address(d.registry), address(d.prize),
            vm.envOr("FAUCET_DRIP_ETH", uint256(1e13)),     // 0.00001 ETH: a gas rebate
            vm.envOr("FAUCET_POT_ETH",  uint256(1e13)),     // 0.00001 ETH to the pot
            0,                                            // no TIMBS leg in the beta
            vm.envOr("FAUCET_COOLDOWN", uint256(86_400))
        );
        f.setDispatcher(c.dispatcher);
        if (c.guardian != address(0)) f.setGuardian(c.guardian);
        f.setEthCap(ethCap);
        f.setTimbsCap(0);
        f.setTimbsPaused(true);

        // The faucet pays claims from its own ETH reserve (fund it with a plain
        // transfer); it has no role on the treasury, so treasury fee flows and
        // buybacks can never starve claims.
    }

    /// @dev Runs in simulation too. Nothing from the Phase-2 game is reused,
    ///      so the checks are that it never started (no player funds in it)
    ///      and that the operator has seen any ETH it leaves behind.
    function _preflight(Cfg memory c, address deployer) internal view {
        // Keys leaked in the 22 October Railway incident (the Sepolia deployer
        // and faucet dispatcher) must never hold a role on mainnet.
        address leakedDeployer   = 0x42536623b503D4926DfAF6173B0357b7DfD19800;
        address leakedDispatcher = 0x490Ae1eC3452c32dA2643715bd310F1eBC87c652;
        address[5] memory roles = [deployer, c.settler, c.dispatcher, c.guardian, c.sink];
        for (uint256 i; i < roles.length; i++) {
            require(roles[i] != leakedDeployer, "PRE-FLIGHT: a role is the leaked deployer key");
            require(roles[i] != leakedDispatcher, "PRE-FLIGHT: a role is the leaked faucet dispatcher key");
        }
        address oldPrize  = vm.envAddress("EXPECT_OLD_PRIZE");
        address oldEscrow = vm.envAddress("OLD_PRIZE_ESCROW_ADDR");
        address oldVault  = vm.envAddress("OLD_YIELD_VAULT_ADDR");
        require(TimbPrize(payable(oldPrize)).gameStarted() == false, "PRE-FLIGHT: old prize already started - this is a live game");
        require(TimbSwapRouter(payable(c.oldRouter)).owner() == deployer, "PRE-FLIGHT: deployer does not own the Phase-1 router (cannot pause it)");
        uint256 leftBehind = oldEscrow.balance + oldVault.balance;
        console.log("PRE-FLIGHT: Phase-2 game (never started) is left in place");
        console.log("  old escrow balance (wei)", oldEscrow.balance);
        console.log("  old vault balance  (wei)", oldVault.balance);
        require(leftBehind == vm.envOr("ACK_LEFT_BEHIND_WEI", uint256(0)),
            "PRE-FLIGHT: the old escrow/vault hold ETH the new game will not use; set ACK_LEFT_BEHIND_WEI to that total to proceed");
    }

    function _report(Cfg memory c, Deployed memory d) internal view {
        require(!d.registry.timbsEntryEnabled(),        "beta: TIMBS entry must be off");
        require(d.registry.extraRoundCostTimbs() == 0,  "beta: extra rounds must be free");
        require(d.registry.maxExtraRounds() == 6,       "beta: max 6 extra rounds");
        require(!d.registry.allowRepeatedChars(),       "beta: no repeated chars");
        require(d.registry.lapsePotBps() == 10_000,     "beta: lapse 100% to pot");
        require(d.registry.refundWindowRounds() == c.refundWindow, "beta: refund window as configured");
        require(d.prize.protocolCutBps() == c.cutBps,            "beta: protocol cut as configured");
        require(d.registry.pendingRefundWindowRounds() == 0, "beta: no staged refund window");
        // Treasury and DEX.
        require(d.treasury.authorisedFeeSenders(address(d.escrow)), "treasury must count the escrow's cut");
        require(d.treasury.prizeEscrow() == address(d.escrow),  "treasury must know the new escrow");
        require(d.treasury.timbsEthPair() == address(0),        "no TIMBS/WETH pair until the TIMBS launch");
        require(d.treasury.router() == address(d.router),       "treasury must use the new router");
        require(d.factory.router() == address(d.router),        "factory must use the new router");
        require(d.factory.feeTo() == address(d.treasury),       "pool protocol share must go to the new treasury");
        require(d.factory.timbsToken() == c.timbs,              "factory must know TIMBS");
        require(d.router.factory() == address(d.factory),       "new router must use the new factory");
        require(d.router.timbPrize() == address(d.prize),       "new router must nudge the new prize");
        require(d.router.treasury() == address(d.treasury),     "new router fee must go to the new treasury");
        require(d.router.protocolFeeBps() == 0,                 "router fee must be 0 (all-in 0.30%)");
        require(d.router.minNudgeAmountIn(c.weth) > 0,          "WETH nudge floor must be set (TS-009)");
        require(d.factory.allPairsLength() == 4,                "only the four beta pairs on the new factory");
        require(d.router.nudgePairs(d.factory.getPairAddress(c.weth, c.usdc)), "WETH/USDC must be a nudge pair (TS-052)");
        require(d.router.nudgePairs(d.factory.getPairAddress(c.wbtc, c.weth)), "WBTC/WETH must be a nudge pair (TS-052)");
        require(d.router.nudgePairs(d.factory.getPairAddress(c.arb,  c.weth)), "ARB/WETH must be a nudge pair (TS-052)");
        require(d.router.nudgePairs(d.factory.getPairAddress(c.link, c.weth)), "LINK/WETH must be a nudge pair (TS-052)");
        require(d.router.ticketNudgesPerSeg() == BETA_TICKET_NUDGES,        "beta: 10 free nudges per ticket per segment (TS-055)");
        require(d.router.publicNudgesPerWallet() == BETA_PUBLIC_PER_WALLET, "beta: 3 public nudges per wallet (TS-055)");
        require(d.router.perTicketPublicNudges() == BETA_PER_TICKET_PUBLIC, "beta: +10 public nudges per live ticket (TS-055)");
        require(TimbSwapRouter(payable(c.oldRouter)).paused(),  "old router must be paused");
        if (c.airdrop != address(0)) require(IAirdropPause(c.airdrop).paused(), "airdrop must be paused");
        // Game wiring.
        require(d.escrow.timbPrize() == address(d.prize),       "escrow must pay the new prize");
        require(d.prize.prizeEscrow() == address(d.escrow),     "prize must pay from the new escrow");
        require(d.prize.router() == address(d.router),          "prize must accept nudges from the new router");
        require(d.vault.timbPrize() == address(d.prize),        "vault must accrue to the new prize");
        require(d.vault.gameRegistry() == address(d.registry),  "vault must weigh the new registry");
        require(d.vault.ratePerSecond1e18() == c.yieldAprBps * 1e18 / 10_000 / 365 days, "vault rate as configured");
        require(d.prize.yieldVault() == address(d.vault) && d.registry.yieldVault() == address(d.vault), "game must use the new vault");
        require(d.registry.timbPrize() == address(d.prize),     "registry must report to the new prize");
        require(d.prize.gameRegistry() == address(d.registry),  "prize must read the new registry");
        require(address(d.prize.entropy()) == address(d.entropy), "prize must draw from the new entropy");
        require(d.entropy.board() == address(d.prize),          "entropy must serve the new prize");
        require(d.prize.eligibleRegistry() == address(d.eligible), "prize must use the new eligible registry");
        require(d.eligible.isEligible(c.weth) && d.eligible.isEligible(c.timbs), "eligible set: TIMBS + WETH");
        require(d.eligible.registeredConsumers(address(d.prize)) && d.eligible.registeredConsumers(address(d.router)),
                "eligible registry must know the new prize and router");
        require(d.faucet.dispatcher() == c.dispatcher,          "faucet dispatcher must be the mainnet hot key");
        require(d.treasury.operator() != address(d.faucet),     "faucet must not be the treasury's operator (self-funded)");
        require(d.faucet.timbsPaused() && d.faucet.timbsCap() == 0, "faucet TIMBS leg must be off");
        require(!d.prize.gameStarted(),                         "deploy must not start the game");

        console.log("\n========== BETA DEPLOY COMPLETE ==========");
        console.log("PrizeEscrow:          ", address(d.escrow));
        console.log("TimbTreasury:         ", address(d.treasury));
        console.log("TimbSwapFactory:      ", address(d.factory));
        console.log("EligibleTokenRegistry:", address(d.eligible));
        console.log("TimbYieldVault:       ", address(d.vault));
        console.log("TimbSwapRouter:       ", address(d.router), "(new; old router paused)");
        console.log("GameRegistry:         ", address(d.registry));
        console.log("TimbPrize:            ", address(d.prize));
        console.log("PrizeVRFEntropy:      ", address(d.entropy));
        console.log("GasFaucet:            ", address(d.faucet));
        console.log("Nudge pairs (empty):  WETH/USDC", d.factory.getPairAddress(c.weth, c.usdc));
        console.log("                      WBTC/WETH", d.factory.getPairAddress(c.wbtc, c.weth));
        console.log("                      ARB/WETH ", d.factory.getPairAddress(c.arb,  c.weth));
        console.log("                      LINK/WETH", d.factory.getPairAddress(c.link, c.weth));
        console.log("==========================================");
        console.log("NEXT (dev-docs/BETA_ETH_ONLY.md, deploy checklist):");
        console.log("1. Add PrizeVRFEntropy as a consumer on VRF sub", c.vrfSubId, "; remove the old entropy");
        console.log("2. Seed the four nudge pairs through the NEW router (seed-pools.js, SEED_PAIRS=beta,");
        console.log("   SEED_ROUTER/SEED_FACTORY = the new addresses) and check the team holds most of each pool's LP");
        console.log("3. Send the faucet's ETH budget to the faucet itself (it pays claims from its own reserve)");
        console.log("   Fund the yield vault reserve (TimbYieldVault.fund) and seed the pot (TimbPrize.addToPot)");
        console.log("4. Record the ten addresses and four pairs in MAINNET_ADDRESSES.md; node scripts/fill-beta-config.js --write");
        console.log("5. TimbPrize.startGame()  (opens round 1)");
        console.log("6. Keepers: settler, faucet, top-trader on the mainnet dispatcher/settler keys");
        console.log("7. Ownership: no timelock handoff until the TIMBS launch (keys stay with the team so a pause is immediate)");
    }
}
