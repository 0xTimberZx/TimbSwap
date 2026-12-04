// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";

import "../contracts/PrizeEscrow.sol";
import "../contracts/GameRegistry.sol";
import "../contracts/TimbPrize.sol";
import "../contracts/VRFEntropy.sol";
import "../contracts/TimbStaking.sol";
import "../contracts/TimbFarm.sol";
import "../contracts/TimbBoostFarm.sol";
import "../contracts/BoostRewarder.sol";
import "../contracts/TimbYieldVault.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IGameClock} from "../contracts/GameClock.sol";
import {MockTIMBS, MockPrizeVRF} from "./PrizeWindows.t.sol";

/**
 * Game clock gate: a stalled game must not keep paying emissions.
 *
 * Every emission contract (staking, LP farm, boost farm, boost rewarder,
 * yield vault) measured time with block.timestamp, so rewards kept accruing
 * while the game sat stuck between segments. The gate adds an ActivityClock
 * that:
 *   - runs with real time while a segment is live;
 *   - freezes 59:59 after the current segment started if no new segment
 *     has started;
 *   - resumes from the second it froze when TimbPrize starts the next segment
 *     (TimbPrize signals it; a broken clock can never block settlement).
 *
 * Emission contracts read time from the clock (freeze and extend): a stall
 * pushes the end of an emission window back instead of losing the budget.
 * With no clock set they fall back to real time. Swap fees and pot inflows
 * from activity are not gated.
 *
 * The tests reach the setters by name (deployCode / low-level calls); they
 * were committed before the gate and failed until it landed.
 *
 * Run: forge test --match-path tests/GameClockGate.t.sol -vvv
 */

interface IActivityClock is IGameClock {
    function onSegmentStart() external;
    function LIVE_SPAN() external view returns (uint256);
}

/// @dev Test-controlled clock for the emission contracts.
contract MockGameClock is IGameClock {
    uint256 public t;
    constructor(uint256 t0) { t = t0; }
    function set(uint256 t1) external { require(t1 >= t, "clock never goes back"); t = t1; }
    function gameTime() external view returns (uint256) { return t; }
}

/// @dev A clock that always reverts: settlement must survive it.
contract RevertingClock {
    function gameTime() external pure returns (uint256) { revert("broken clock"); }
    function onSegmentStart() external pure { revert("broken clock"); }
}

contract GateToken is ERC20 {
    constructor(string memory n) ERC20(n, n) {}
    function mint(address to, uint256 a) external { _mint(to, a); }
}

abstract contract GateHelpers is Test {
    /// @dev Calls setActivityClock(clock) on `target`; fails the test if the
    ///      setter is missing or refuses.
    function _wire(address target, address clock) internal {
        (bool ok, bytes memory ret) =
            target.call(abi.encodeWithSignature("setActivityClock(address)", clock));
        if (!ok) {
            emit log_named_address("setActivityClock failed on", target);
            if (ret.length > 0) assembly { revert(add(ret, 32), mload(ret)) }
            revert("setActivityClock(address) missing");
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Part A: the ActivityClock against the real game
// ═══════════════════════════════════════════════════════════════════════════

contract ActivityClockTest is GateHelpers {
    TimbPrize    prize;
    MockPrizeVRF coord;
    VRFEntropy   entropy;
    GameRegistry registry;
    IActivityClock clock;

    uint256 constant LIVE = 59 minutes + 59 seconds;

    function setUp() public {
        MockTIMBS timbs = new MockTIMBS();
        PrizeEscrow escrow = new PrizeEscrow();
        registry = new GameRegistry(address(timbs), address(0xBEEF), address(0), 2e18, 1e18);
        prize    = new TimbPrize(address(escrow), address(registry), address(this));
        coord    = new MockPrizeVRF();
        entropy  = new VRFEntropy(address(coord), bytes32(uint256(0xABC)), 42, 3, 200_000, hex"1234");
        entropy.setBoard(address(prize));
        prize.setEntropy(address(entropy));
        registry.setTimbPrize(address(prize));
        escrow.setTimbPrize(address(prize));
        vm.warp(1_000_000);
        prize.startGame();

        clock = IActivityClock(deployCode("ActivityClock.sol:ActivityClock", abi.encode(address(prize))));
        _wire(address(prize), address(clock));
    }

    /// @dev Arm at `armAt`, fulfil, lock at `lockAt` (absolute warps: via-ir
    ///      caches block.timestamp across vm.warp).
    function _settleAt(uint256 armAt, uint256 lockAt) internal {
        uint256 round = prize.currentRound();
        uint256 seg   = prize.currentSegment();
        vm.warp(armAt);
        prize.settleSegment();
        (uint256 reqId, , , ) = entropy.draws(prize.saltFor(round, seg));
        coord.fulfil(address(entropy), reqId, uint256(keccak256(abi.encode(round, seg))));
        vm.warp(lockAt);
        prize.settleSegment();
        if (prize.currentRound() > round) registry.onRoundSettled(round, 0);
    }

    function _armTime(uint256 start) internal view returns (uint256) {
        return start + prize.INTERACTION_WINDOW() + 1;
    }

    function test_Gate_LiveSpanIs5959() public view {
        assertEq(clock.LIVE_SPAN(), LIVE, "freeze 59:59 after a segment starts");
    }

    function test_Gate_ClockRunsDuringSegment() public {
        uint256 start = prize.segmentStartTime();
        uint256 g0 = clock.gameTime();
        vm.warp(start + 30 minutes);
        assertEq(clock.gameTime(), g0 + 30 minutes, "runs with real time while live");
    }

    function test_Gate_ClockFreezesAt5959WithoutNewSegment() public {
        uint256 start = prize.segmentStartTime();
        uint256 g0 = clock.gameTime();
        vm.warp(start + LIVE);
        uint256 frozen = clock.gameTime();
        assertEq(frozen, g0 + LIVE, "reaches 59:59");
        vm.warp(start + 10 hours);
        assertEq(clock.gameTime(), frozen, "stuck game: clock frozen");
        vm.warp(start + 9 days);
        assertEq(clock.gameTime(), frozen, "still frozen days later");
    }

    function test_Gate_ClockResumesWhereItFroze_LateLock() public {
        uint256 start  = prize.segmentStartTime();
        uint256 g0     = clock.gameTime();
        uint256 lockAt = start + prize.SEGMENT_DURATION() + 52 minutes; // slow VRF
        _settleAt(_armTime(start), lockAt);
        assertEq(prize.segmentStartTime(), lockAt, "late lock starts the segment at lock time");
        assertEq(clock.gameTime(), g0 + LIVE, "resumes from the frozen second, no jump");
        vm.warp(lockAt + 10 minutes);
        assertEq(clock.gameTime(), g0 + LIVE + 10 minutes, "then runs again");
    }

    function test_Gate_ClockResumes_DeepStall() public {
        uint256 start  = prize.segmentStartTime();
        uint256 g0     = clock.gameTime();
        uint256 lockAt = start + 3 days;
        _settleAt(_armTime(start), lockAt);
        assertEq(clock.gameTime(), g0 + LIVE, "3-day stall adds nothing");
        vm.warp(lockAt + LIVE);
        assertEq(clock.gameTime(), g0 + 2 * LIVE, "second segment runs its full span");
    }

    function test_Gate_HealthyGame_LosesOnlyTheSettleGap() public {
        // via-ir caches block.timestamp across vm.warp: track wall time by hand.
        uint256 wall0 = prize.segmentStartTime();
        uint256 wallNow;
        uint256 g0    = clock.gameTime();
        uint256 last  = g0;
        // A full round on time: each lock 1 s past the 60:00 mark.
        for (uint256 i = 0; i < 6; i++) {
            uint256 s = prize.segmentStartTime();
            wallNow = s + prize.SEGMENT_DURATION() + 1;
            _settleAt(_armTime(s), wallNow);
            uint256 g = clock.gameTime();
            assertGe(g, last, "never goes backwards");
            last = g;
        }
        assertEq(prize.currentRound(), 2);
        uint256 wallSpent = wallNow - wall0;
        uint256 gameSpent = clock.gameTime() - g0;
        // Frozen from 59:59 until each lock at 60:01: 2 s per segment.
        assertEq(wallSpent - gameSpent, 6 * 2, "healthy game loses only the settle gap");
    }

    function test_Gate_OnlyPrizeCanSignal() public {
        vm.prank(address(0xBAD));
        vm.expectRevert();
        clock.onSegmentStart();
    }

    function test_Gate_BrokenClockNeverBlocksSettlement() public {
        RevertingClock bad = new RevertingClock();
        _wire(address(prize), address(bad));
        uint256 start = prize.segmentStartTime();
        _settleAt(_armTime(start), start + prize.SEGMENT_DURATION() + 1);
        assertEq(prize.currentSegment(), 2, "settled despite a reverting clock");
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Part B: emission contracts read the clock (freeze and extend)
// ═══════════════════════════════════════════════════════════════════════════

contract EmissionGateTest is GateHelpers {
    GateToken timbs;
    GateToken lp;
    TimbStaking staking;
    TimbFarm farm;
    MockGameClock clock;

    address alice = address(0xA11CE);
    uint256 constant FUND = 1_000 ether;
    uint256 constant DUR  = 30 days;
    uint256 constant DUST = 1e9;
    uint256 wall0;

    function setUp() public {
        vm.warp(10_000_000);
        wall0 = 10_000_000;
        timbs   = new GateToken("TIMBS");
        lp      = new GateToken("LP");
        staking = new TimbStaking(address(timbs), 0);
        farm    = new TimbFarm(address(timbs), 0);
        farm.setLpToken(address(lp));
        timbs.mint(address(this), 10_000 ether);
        timbs.approve(address(staking), type(uint256).max);
        timbs.approve(address(farm), type(uint256).max);
        timbs.mint(alice, 10 ether);
        lp.mint(alice, 10 ether);
        vm.startPrank(alice);
        timbs.approve(address(staking), type(uint256).max);
        lp.approve(address(farm), type(uint256).max);
        vm.stopPrank();

        clock = new MockGameClock(wall0);
    }

    function _start() internal {
        _wire(address(staking), address(clock));
        _wire(address(farm), address(clock));
        staking.notifyRewardAmount(FUND, DUR);
        farm.notifyRewardAmount(FUND, DUR);
        vm.startPrank(alice);
        staking.stake(10 ether);
        farm.stake(10 ether);
        vm.stopPrank();
    }

    // ─── Staking ────────────────────────────────────────────────────────────

    function test_Gate_Staking_NoAccrualWhileFrozen() public {
        _start();
        clock.set(wall0 + 1 days);
        vm.warp(wall0 + 1 days);
        uint256 e = staking.earned(alice);
        assertApproxEqAbs(e, FUND / 30, DUST, "one game day paid");

        vm.warp(wall0 + 6 days); // five-day stall: clock frozen
        assertEq(staking.earned(alice), e, "nothing accrues while the game is stuck");
    }

    function test_Gate_Staking_FreezeAndExtend_FullBudget() public {
        _start();
        clock.set(wall0 + 15 days); vm.warp(wall0 + 15 days);
        vm.warp(wall0 + 20 days);   // five-day stall
        assertApproxEqAbs(staking.earned(alice), FUND / 2, DUST, "half paid at the stall");

        // 30 wall days in: only 25 game days have run.
        clock.set(wall0 + 25 days); vm.warp(wall0 + 30 days);
        assertApproxEqAbs(staking.earned(alice), FUND * 25 / 30, DUST, "window extended by the stall");

        // 35 wall days = 30 game days: the full budget is paid.
        clock.set(wall0 + 30 days); vm.warp(wall0 + 35 days);
        assertApproxEqAbs(staking.earned(alice), FUND, DUST, "full budget paid in game time");
    }

    function test_Gate_Staking_ExitWorksWhileFrozen() public {
        _start();
        clock.set(wall0 + 3 days); vm.warp(wall0 + 3 days);
        vm.warp(wall0 + 8 days);    // frozen
        uint256 owed = staking.earned(alice);
        vm.prank(alice); staking.exit();
        assertApproxEqAbs(timbs.balanceOf(alice), 10 ether + owed, DUST, "stake and earned rewards out");
    }

    function test_Gate_Staking_WiringMidPeriodChangesNothingOwed() public {
        staking.notifyRewardAmount(FUND, DUR);
        vm.prank(alice); staking.stake(10 ether);
        vm.warp(wall0 + 10 days);
        uint256 before = staking.earned(alice);

        // The clock reads far behind wall time when it is wired in.
        MockGameClock behind = new MockGameClock(wall0 - 100 days);
        _wire(address(staking), address(behind));
        assertApproxEqAbs(staking.earned(alice), before, DUST, "wiring neither pays nor claws back");

        behind.set(wall0 - 100 days + 5 days);
        assertApproxEqAbs(staking.earned(alice), before + FUND / 6, DUST, "then accrues in game time");
        // 10 days already ran; 20 remain in game time.
        behind.set(wall0 - 100 days + 20 days);
        assertApproxEqAbs(staking.earned(alice), FUND, DUST, "remaining window intact");
    }

    function test_Gate_Staking_UnwiringResumesRealTimeWithoutTheGap() public {
        _start();
        clock.set(wall0 + 2 days); vm.warp(wall0 + 2 days);
        vm.warp(wall0 + 9 days); // frozen for 7 days
        uint256 before = staking.earned(alice);
        _wire(address(staking), address(0)); // e.g. the game was retired
        assertApproxEqAbs(staking.earned(alice), before, DUST, "stall is not back-paid");
        vm.warp(wall0 + 10 days);
        assertApproxEqAbs(staking.earned(alice), before + FUND / 30, DUST, "real time from here");
    }

    function test_Gate_Staking_NoClock_RealTime() public {
        // Guard: unwired contracts behave exactly as before.
        staking.notifyRewardAmount(FUND, DUR);
        vm.prank(alice); staking.stake(10 ether);
        vm.warp(wall0 + 15 days);
        assertApproxEqAbs(staking.earned(alice), FUND / 2, DUST);
    }

    // ─── LP farm ────────────────────────────────────────────────────────────

    function test_Gate_Farm_NoAccrualWhileFrozen() public {
        _start();
        clock.set(wall0 + 1 days); vm.warp(wall0 + 1 days);
        uint256 e = farm.earned(alice);
        vm.warp(wall0 + 6 days);
        assertEq(farm.earned(alice), e, "farm frozen with the game");
    }

    function test_Gate_Farm_FreezeAndExtend_FullBudget() public {
        _start();
        clock.set(wall0 + 10 days); vm.warp(wall0 + 10 days);
        vm.warp(wall0 + 40 days);  // a month stuck
        clock.set(wall0 + 30 days); vm.warp(wall0 + 60 days);
        assertApproxEqAbs(farm.earned(alice), FUND, DUST, "full budget paid in game time");
    }
}

// ─── Boost farm and boost rewarder ──────────────────────────────────────────

contract BoostGateTest is GateHelpers {
    GateToken timbs;
    GateToken lp;
    GateToken reward;
    TimbBoostFarm farm;
    BoostRewarder rewarder;
    MockGameClock clock;

    address alice = address(0xA11CE);
    uint256 constant WINDOW = 10 days;
    uint256 constant FUND   = 1_000 ether;
    uint256 constant DUST   = 1e9;
    uint256 wall0;

    function setUp() public {
        vm.warp(10_000_000);
        wall0  = 10_000_000;
        timbs  = new GateToken("TIMBS");
        lp     = new GateToken("LP");
        reward = new GateToken("RWD");
        farm = new TimbBoostFarm(address(timbs), WINDOW, address(0));
        farm.addPool(address(lp), 100);
        rewarder = new BoostRewarder(address(farm), address(reward), WINDOW);
        farm.addPoolHook(0, address(rewarder));

        clock = new MockGameClock(wall0);
        _wire(address(farm), address(clock));
        _wire(address(rewarder), address(clock));

        lp.mint(alice, 10 ether);
        vm.startPrank(alice);
        lp.approve(address(farm), type(uint256).max);
        farm.deposit(0, 10 ether);
        vm.stopPrank();

        timbs.mint(address(this), FUND);
        timbs.approve(address(farm), FUND);
        farm.notifyRewardAmount(FUND);
        reward.mint(address(this), FUND);
        reward.approve(address(rewarder), FUND);
        rewarder.notifyRewardAmount(FUND);
    }

    function test_Gate_BoostFarm_NoAccrualWhileFrozen() public {
        clock.set(wall0 + 1 days); vm.warp(wall0 + 1 days);
        uint256 p = farm.pendingReward(0, alice);
        assertApproxEqAbs(p, FUND / 10, DUST, "one game day paid");
        vm.warp(wall0 + 4 days);
        assertEq(farm.pendingReward(0, alice), p, "boost farm frozen with the game");
    }

    function test_Gate_BoostFarm_FreezeAndExtend_FullBudget() public {
        clock.set(wall0 + 5 days); vm.warp(wall0 + 5 days);
        vm.warp(wall0 + 12 days); // stall past the wall-clock finish
        clock.set(wall0 + 10 days); vm.warp(wall0 + 17 days);
        assertApproxEqAbs(farm.pendingReward(0, alice), FUND, DUST, "full window paid in game time");
    }

    function test_Gate_BoostRewarder_NoAccrualWhileFrozen() public {
        clock.set(wall0 + 1 days); vm.warp(wall0 + 1 days);
        uint256 p = rewarder.pendingReward(0, alice);
        assertApproxEqAbs(p, FUND / 10, DUST, "one game day paid");
        vm.warp(wall0 + 4 days);
        assertEq(rewarder.pendingReward(0, alice), p, "rewarder frozen with the game");
    }

    function test_Gate_BoostRewarder_FreezeAndExtend_FullBudget() public {
        clock.set(wall0 + 5 days); vm.warp(wall0 + 5 days);
        vm.warp(wall0 + 12 days);
        clock.set(wall0 + 10 days); vm.warp(wall0 + 17 days);
        assertApproxEqAbs(rewarder.pendingReward(0, alice), FUND, DUST, "full window paid in game time");
    }
}

// ─── Yield vault ────────────────────────────────────────────────────────────

contract YieldVaultGateTest is GateHelpers {
    TimbYieldVault vault;
    MockGameClock clock;
    address registry = address(0xA1);
    uint256 wall0;

    receive() external payable {}

    function setUp() public {
        vm.warp(10_000_000);
        wall0 = 10_000_000;
        vault = new TimbYieldVault();
        vault.setGameRegistry(registry);
        vault.setTimbPrize(address(this));
        vault.setYieldAPRBps(1000);
        vault.fund{value: 5 ether}();
        clock = new MockGameClock(wall0);
        _wire(address(vault), address(clock));
        vm.prank(registry);
        vault.register(1, address(0), 1 ether);
    }

    function test_Gate_YieldVault_NoAccrualWhileFrozen() public {
        clock.set(wall0 + 10 days); vm.warp(wall0 + 10 days);
        uint256 a = vault.previewAccrued();
        assertGt(a, 0, "accrues while the game runs");
        vm.warp(wall0 + 40 days);
        assertEq(vault.previewAccrued(), a, "yield to the pot frozen with the game");
        assertEq(vault.harvest(), a, "harvest pays only game-time yield");
    }

    function test_Gate_YieldVault_ResumesAfterStall() public {
        clock.set(wall0 + 10 days); vm.warp(wall0 + 10 days);
        uint256 a = vault.previewAccrued();
        vm.warp(wall0 + 40 days);
        clock.set(wall0 + 20 days); vm.warp(wall0 + 50 days);
        assertApproxEqRel(vault.previewAccrued(), 2 * a, 1e12, "ten more game days, not forty");
    }
}
