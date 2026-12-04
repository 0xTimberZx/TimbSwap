// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

using SafeERC20 for IERC20;

// ─── Interfaces ──────────────────────────────────────────────────────────

/// @notice ActivityClock: told each time a segment starts (game clock gate).
interface IActivityClockSignal {
    function onSegmentStart() external;
}

interface IPrizeEscrow {
    // NOTE: 3-arg signature matching PrizeEscrow.pay(to, amount, round).
    // The old 2-arg interface declaration had a selector mismatch that made
    // every claimWinnings() call revert against the real escrow.
    function pay(address to, uint256 amount, uint256 round) external;
    function balance() external view returns (uint256);
    function deposit() external payable;
}

/// @dev The prize game's async VRF entropy module (a dedicated VRFEntropy
///      instance, mirroring the board's gen-9 path). One word per segment.
interface IVRFEntropy {
    function requestFor(bytes32 salt) external returns (uint256 requestId);
    function rerequest(bytes32 salt) external returns (uint256 requestId);
    function isReady(bytes32 salt) external view returns (bool);
    function isRequested(bytes32 salt) external view returns (bool);
    function entropyFor(bytes32 salt) external view returns (bytes32);
}

interface IGameRegistry {
    function verifyEntryExisted(address player, uint256 round)
        external view returns (bool, bytes6);
    function verifyEntryValid(address player, uint256 round)
        external view returns (bool, bytes6);
    function getStringEntrants(uint256 round, bytes6 string6)
        external view returns (address[] memory);
    function getRoundEntrants(uint256 round)
        external view returns (address[] memory);
    function roundEntrantsLength(uint256 round) external view returns (uint256);
    function allowRepeatedChars() external view returns (bool);
    function activateRoundEntries(uint256 round, address[] calldata players) external;
    function recordWinners(uint256 round, address[] calldata winners) external;
    function setCurrentRound(uint256 round) external;
    function onGameStarted() external;
}

interface ITimbYieldVaultPrize {
    function harvest() external returns (uint256);
}

interface IEligibleTokenRegistry {
    function isEligible(address token) external view returns (bool);
}

/**
 * @title TimbPrize
 * @notice Prize game round logic, scroll mechanic, settlement, and payouts.
 *
 * Architecture:
 *   - Perpetual self-continuing rounds (6 hours each).
 *   - 6 segments per round: 59:45 interaction + 0:15 settlement.
 *   - positionCounter increments +1 per eligible swap (via nudgeScroll).
 *   - Winning string = the 6 per-segment LOCKED characters (jittered).
 *   - Lock (per segment, §13.2, H1): each segment is armed AFTER its
 *     interaction window (Chainlink VRF v2.5, one word per segment via the
 *     dedicated VRFEntropy module) and locked once the word lands. The char is
 *     jittered from the VRF word but kept in the SAME class as the frozen live
 *     char — letter→letter (mod 26), digit→digit (mod 10). Swaps let a player
 *     aim the class (letter vs digit) BEFORE arm; the exact character within
 *     that class is drawn afterward and is unaimable. Replaces the earlier
 *     grindable blockhash(n-1) entropy.
 *   - Winners: exact 6-char match, equal split, remainder (r) snowballs.
 *   - Prize ETH held in PrizeEscrow, paid on winner claim.
 *   - Dual-layer verification at settlement via GameRegistry.
 *
 * Prize pool accounting (balance sheet):
 *   currentAccumulatedRewards — live building pot
 *   gameUnclaimed_winningsPool — documented winners pending claim
 *   Entry escrow in GameRegistry — completely separate, never touched here
 *
 * Security:
 *   - ReentrancyGuard on claimWinnings(), nudgeScroll(), settleSegment().
 *   - settleSegment() is PERMISSIONLESS — the timing guard (reverts before
 *     the interaction window elapses) is what protects the game, not the
 *     caller. The settler keeper remains as a liveness backstop.
 *   - nudgeScroll() settles a due segment lazily instead of reverting, so
 *     the game cannot stall in its settlement window while in use.
 *   - Winner claim verified via dual-layer GameRegistry check.
 *   - ETH never held here — all prize ETH in PrizeEscrow.
 *   - Per-function pause (entries, settlement pausable independently).
 *
 * Deployment:
 *   1. Deploy PrizeEscrow → Deploy TimbPrize(escrow, registry, router)
 *   2. registry.setTimbPrize(address(this))
 *   3. router.setTimbPrize(address(this))
 *   4. setEligibleRegistry(address)
 *   5. Fund PrizeEscrow with initial ETH
 *   6. startGame() — begins round #1
 */
contract TimbPrize is Ownable2Step, ReentrancyGuard {

    // ─── Constants ───────────────────────────────────────────────────────────

    /// @notice 36-character alphabet: A-Z then 0-9.
    bytes constant ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

    /// @notice Segment interaction window: 59 min 45 sec.
    uint256 public constant INTERACTION_WINDOW = 59 minutes + 45 seconds;

    /// @notice Settlement window: 15 seconds.
    uint256 public constant SETTLEMENT_WINDOW = 15 seconds;

    /// @notice Full segment duration.
    uint256 public constant SEGMENT_DURATION = INTERACTION_WINDOW + SETTLEMENT_WINDOW;
    /// @notice A lock this far past the 60-minute mark still anchors the next
    ///         segment to the grid; later locks start it at lock time.
    uint256 public constant GRID_GRACE = 2 minutes;

    /// @notice Segments per round.
    uint256 public constant SEGMENTS_PER_ROUND = 6;

    /// @notice Full round duration (6 hours).
    uint256 public constant ROUND_DURATION = SEGMENT_DURATION * SEGMENTS_PER_ROUND;

    /// @notice Prize claim window: 2 rounds from the round a winner matched,
    ///         with no grace round. Runs on its own clock — deliberately
    ///         decoupled from GameRegistry's 4-round principal refund window
    ///         (a winner who lets the prize lapse keeps their full principal
    ///         window; the lapsed prize recycles to the pot).
    uint256 public constant CLAIM_WINDOW_ROUNDS = 2;

    // ─── State ───────────────────────────────────────────────────────────────

    /// @notice PrizeEscrow — holds all prize ETH.
    address public prizeEscrow;

    /// @notice VRFEntropy — per-segment Chainlink VRF v2.5 words (H1). Replaces
    ///         the grindable blockhash entropy for the winning character.
    IVRFEntropy public entropy;

    /// @notice GameRegistry — entry storage and verification.
    address public gameRegistry;

    /// @notice TimbSwapRouter — authorised to call nudgeScroll().
    address public router;

    /// @notice EligibleTokenRegistry — token eligibility check.
    address public eligibleRegistry;

    /// @notice Settler address — authorised to call settleSegment().
    address public settler;

    /// @notice TimbYieldVault — active-escrow yield harvested into the pot
    ///         at each round settlement (address(0) = yield disabled).
    address public yieldVault;

    /// @notice Scroll position counter — increments +1 per eligible swap.
    uint256 public positionCounter;

    /// @notice Per-segment digit nudge counters. Index = segment number (1-6).
    mapping(uint256 => uint256) public segmentDigitCounter;

    /// @notice Whether each segment's digit is locked (settled).
    mapping(uint256 => bool) public segmentDigitLocked;

    /// @notice The class (letter vs digit) SNAPSHOTTED at arm time for each
    ///         segment — true = letter (A-Z), false = digit (0-9). The lock
    ///         reads this, NOT the live counter, so a nudge landing between arm
    ///         and lock can never change the winning char's class even if the
    ///         nudgeScroll settlement-window guard were ever bypassed. Aiming
    ///         the class stays fully available BEFORE arm; it just can't move
    ///         after the VRF draw is requested. Set in _settleDueSegment's arm
    ///         branch; reset each round alongside segmentDigitLocked.
    mapping(uint256 => bool) public segmentArmedIsLetter;

    /// @notice The LOCKED character per segment for the current round —
    ///         the nudge counter jittered with the settling block's entropy
    ///         (§13.2). This, not counter % 36, is what the winning string
    ///         is built from. Cleared at each round start.
    mapping(uint256 => bytes1) public segmentLockedChar;

    /// @notice Current round number (starts at 0, first game round = 1).
    uint256 public currentRound;

    /// @notice Current segment within the round (1–6).
    uint256 public currentSegment;

    /// @notice Timestamp when the current segment started.
    uint256 public segmentStartTime;

    /// @notice Whether the game has been started.
    bool public gameStarted;

    /// @notice Current accumulated rewards (live prize pot, in ETH wei).
    uint256 public currentAccumulatedRewards;

    /// @notice The pot as it stood when the round's final segment armed its VRF
    ///         draw. Once that word lands the winning string is knowable before
    ///         the lock, so a known winner could push recyclable winnings, lapse
    ///         shares or LP fees into the pot they are about to collect. The round
    ///         pays from this snapshot (plus the settle-time yield harvest, which no
    ///         caller can trigger); anything credited after the arm rolls to the
    ///         next round. Zero outside the final segment's arm-to-lock gap.
    uint256 public armedPot;

    /// @notice Undistributed winnings documented for winners pending claim.
    uint256 public gameUnclaimed_winningsPool;

    /// @notice Owner-set protocol cut % from round settlement (basis points).
    uint256 public protocolCutBps;

    /// @notice Cumulative protocol cut deducted from settled pots and held in
    ///         PrizeEscrow, awaiting delivery via withdrawProtocolCut(). Without
    ///         this the cut left the tracked pot but was never accounted or paid.
    uint256 public protocolCutAccrued;

    /// @notice Lifetime protocol cut taken across every settlement. Never
    ///         decreases — withdrawals only reduce protocolCutAccrued — so
    ///         "revenue to date" is one read, not a log scan.
    uint256 public protocolCutTotal;

    /// @notice Frozen winning string for each round.
    mapping(uint256 => bytes6) public roundWinningString;

    /// @notice Frozen pot for each round (post-protocol-cut).
    mapping(uint256 => uint256) public roundPotAmount;

    /// @notice Winners documented per round.
    mapping(uint256 => address[]) public roundWinners;

    /// @notice Per-winner payout amount per round.
    mapping(uint256 => uint256) public roundPerWinnerAmount;

    /// @notice Remainder (r) for each round.
    mapping(uint256 => uint256) public roundRemainder;

    /// @notice Whether a winner has claimed for a round.
    mapping(uint256 => mapping(address => bool)) public hasClaimed;

    /// @notice Whether a round's unclaimed winnings were recycled to the pot.
    mapping(uint256 => bool) public roundRecycled;

    /// @notice Per-function pause flags.
    bool public entriesPaused;
    bool public settlementPaused;

    /// @notice Retired-prize fence (fix-list 48). Set by the owner at a
    ///         migration. A retired prize can no longer arm, lock, settle or
    ///         nudge and stops harvesting yield, but its already-settled rounds
    ///         stay claimable and the protocol cut stays withdrawable. Mirrors
    ///         PrizeEscrow.retiredPrize / GameRegistry.retired.
    bool public retired;

    /// @notice Game clock the emission contracts read (address(0) = none).
    ///         Told each time a segment starts, so emissions freeze while the
    ///         game is stalled and resume when it moves again.
    address public activityClock;

    /// @notice Gas forwarded to the clock signal. A clock that fails inside it
    ///         is skipped; settlement never waits on the clock.
    uint256 public constant CLOCK_SIGNAL_GAS = 80_000;

    // ─── Events ──────────────────────────────────────────────────────────────

    event GameStarted(uint256 timestamp);
    event RoundStarted(uint256 indexed round, uint256 timestamp);
    event ActivityClockSet(address indexed clock);
    event SegmentAdvanced(uint256 indexed round, uint256 segment, uint256 timestamp);
    event ScrollNudged(uint256 newPosition, uint256 indexed round, uint256 segment);
    event PositionFrozen(uint256 indexed round, uint256 position, bytes6 winningString);
    event RoundSettled(
        uint256 indexed round,
        bytes6  winningString,
        uint256 potAmount,
        uint256 numWinners,
        uint256 remainderR,
        uint256 totalEntries,
        uint256 timestamp
    );
    event WinningsClaimed(address indexed winner, uint256 indexed round, uint256 amount);
    event PotFunded(uint256 amount, address indexed from);
    /// @notice Emitted at settlement when a round's pot (or its dust remainder)
    ///         snowballs into the next round. This is an ACCOUNTING carry only —
    ///         no ETH moves (the pot's ETH already sits in PrizeEscrow), so no
    ///         Deposited event fires. Analytics reads this to surface how much
    ///         the pot is carrying over each round. numWinners == 0 means the
    ///         whole pot carried (no valid match); >0 means only leftover dust.
    event PotCarried(uint256 indexed round, uint256 carriedAmount, uint256 numWinners);
    event YieldHarvested(uint256 indexed round, uint256 amount);
    /// @notice Emitted when the settlement yield harvest is skipped because the
    ///         vault call reverted (e.g. the vault's onlyTimbPrize guard still
    ///         points at a stale prize after a migration). The try/catch keeps
    ///         settlement live, so without this the failure is invisible — yield
    ///         accrues in the vault but never reaches the pot. Watch for this to
    ///         catch a mis-wired vault↔prize link.
    event YieldHarvestFailed(uint256 indexed round);
    /// @notice Emitted when harvested yield was pulled from the vault but the
    ///         PrizeEscrow deposit was rejected. The ETH strands on this
    ///         contract (pot not credited, per M2) and self-heals on the next
    ///         successful deposit — surfaced so the stall is observable.
    event YieldDepositFailed(uint256 indexed round, uint256 amount);
    event UnclaimedRecycled(uint256 indexed round, uint256 amount);
    event ProtocolCutTaken(uint256 indexed round, uint256 amount);
    event ProtocolCutWithdrawn(address indexed to, uint256 amount);
    event ERC20Recovered(address indexed token, address indexed to, uint256 amount);
    event SettlerUpdated(address indexed newSettler);
    event ProtocolCutSet(uint256 bps);
    event EntropySet(address indexed entropy);
    event RouterSet(address indexed router);
    event EligibleRegistrySet(address indexed registry);
    event GameRegistrySet(address indexed registry);
    event PrizeEscrowSet(address indexed escrow);
    /// @notice ETH credited to the pot after the final segment armed, rolled to
    ///         the next round instead of the round being settled.
    event LateInflowDeferred(uint256 indexed round, uint256 amount);
    event YieldVaultSet(address indexed vault);
    event PrizeRetired();
    event SegmentArmed(uint256 indexed round, uint256 indexed segment, uint256 requestId);

    // ─── Errors ──────────────────────────────────────────────────────────────

    error ZeroAddress();
    error ZeroAmount();
    error GameNotStarted();
    error PrizeIsRetired();
    error GameAlreadyStarted();
    error NotSettler();
    error NotRouter();
    error NotYieldVault();
    error SegmentNotComplete(uint256 elapsed, uint256 required);
    error NotInSettlementWindow();
    error InSettlementWindow();
    error RoundNotSettled(uint256 round);
    error AlreadyClaimed(address winner, uint256 round);
    error NotAWinner(address caller, uint256 round);
    error ClaimWindowExpired(uint256 round);
    error EntriesPaused();
    error EntropyNotSet();
    error SettlementPaused();
    error InsufficientPotBalance();
    error SettlingDigit();
    error ClockSignalGas();

    // ─── Modifiers ────────────────────────────────────────────────────────────
    // (No onlySettler — settleSegment() is permissionless; `settler` remains
    //  as the keeper's identity for ops/telemetry only.)

    modifier onlyRouter() {
        if (msg.sender != router) revert NotRouter();
        _;
    }

    modifier whenGameStarted() {
        if (!gameStarted) revert GameNotStarted();
        _;
    }

    /// @dev Retired-prize fence: only the paths that advance or settle the
    ///      game. Claims and the protocol cut deliberately do not carry it.
    modifier whenNotRetired() {
        if (retired) revert PrizeIsRetired();
        _;
    }

    // ─── Constructor ──────────────────────────────────────────────────────────

    constructor(
        address _prizeEscrow,
        address _gameRegistry,
        address _router
    ) Ownable(msg.sender) {
        if (_prizeEscrow  == address(0)) revert ZeroAddress();
        if (_gameRegistry == address(0)) revert ZeroAddress();
        if (_router       == address(0)) revert ZeroAddress();

        prizeEscrow  = _prizeEscrow;
        gameRegistry = _gameRegistry;
        router       = _router;
        settler      = msg.sender;
        protocolCutBps  = 200;
    }

    // ─── Game Lifecycle ───────────────────────────────────────────────────────

    function startGame() external onlyOwner whenNotRetired {
        if (gameStarted) revert GameAlreadyStarted();
        if (address(entropy) == address(0)) revert EntropyNotSet(); // H1: VRF must be wired
        gameStarted      = true;
        currentRound     = 1;
        currentSegment   = 1;
        segmentStartTime = block.timestamp;
        _signalClock();

        // Reset digit counters for round 1
        for (uint256 i = 1; i <= SEGMENTS_PER_ROUND; i++) {
            segmentDigitCounter[i]   = 0;
            segmentDigitLocked[i]    = false;
            segmentArmedIsLetter[i]  = false; // re-snapshotted at each arm
        }

        // Begin a fresh game epoch in the registry (bumps generation on every
        // prize deploy after the first, retiring the prior game's tickets) and
        // sets its round to 1. Replaces a bare setCurrentRound(1).
        IGameRegistry(gameRegistry).onGameStarted();
        // Round-1 entrants are activated the SAME way as every later round:
        // permissionlessly and in bounded chunks by the keeper via
        // GameRegistry.activateRoundEntries(currentRound, chunk). Activating them
        // synchronously here copied+looped the whole (sybil-floodable) round-1
        // array, so a pre-launch flood could OOG-revert startGame() forever and
        // permanently brick the deployment (C1). Never touch the full array here.

        emit GameStarted(block.timestamp);
        emit RoundStarted(currentRound, block.timestamp);
        emit SegmentAdvanced(currentRound, currentSegment, block.timestamp);
    }

    // ─── Scroll Mechanic ──────────────────────────────────────────────────────

    /**
     * @notice Nudge the active digit +1.
     * @dev Only affects the current segment's digit counter.
     *      Global positionCounter also increments (for entropy + analytics).
     *
     *      LAZY SETTLEMENT: if the segment's interaction window has already
     *      elapsed, the nudge settles it first (locking the digit exactly as
     *      the keeper would — no nudges landed since the boundary) and then
     *      applies to the fresh segment. The game can never sit stuck in a
     *      settlement window while someone is playing it; nudges only stay
     *      blocked if settlement itself is paused by the owner.
     */
    function nudgeScroll()
        external
        nonReentrant
        onlyRouter
        whenGameStarted
        whenNotRetired
    {
        // TS-019: the owner's entry pause freezes every meter input. Swaps keep
        // working (the router catches this and skips the nudge); advanceScroll
        // is refused. Settlement continues through the keeper's settleSegment.
        if (entriesPaused) revert EntriesPaused();
        if (_isInSettlementWindow()) {
            if (settlementPaused) revert InSettlementWindow();
            _settleDueSegment();
            // H1: the settle attempt may only ARM the segment (VRF word not in
            // yet) without advancing. While still awaiting the lock, the class is
            // frozen — do NOT nudge, or a fulfilled word could be paired with a
            // steered class. Nudge only once the segment has actually advanced.
            if (_isInSettlementWindow()) return;
        }
        positionCounter++;
        segmentDigitCounter[currentSegment]++;
        emit ScrollNudged(positionCounter, currentRound, currentSegment);
    }

    function isSettlementWindow() external view returns (bool) {
        return _isInSettlementWindow();
    }

    /// @dev Elapsed time in the current segment. Saturates at 0 while a
    ///      grid-anchored segment's official start is still a few seconds in
    ///      the future (a settle that lands inside the 59:45–60:00
    ///      intermission dates the next segment at the exact 60:00 mark).
    function _elapsedInSegment() internal view returns (uint256) {
        return block.timestamp > segmentStartTime
            ? block.timestamp - segmentStartTime
            : 0;
    }

    /// @dev Start of the next segment. A lock up to GRID_GRACE past the
    ///      60-minute mark (normal VRF latency) anchors to the mark, so a
    ///      healthy game stays on the hourly grid; a settle inside the
    ///      59:45–60:00 intermission also dates the next segment at 60:00.
    ///      A later lock (a slow VRF fulfilment) starts the next segment at
    ///      lock time, so it keeps its full interaction window instead of
    ///      losing the delay. Rounds run later on slow days.
    function _nextSegmentStart() internal view returns (uint256) {
        uint256 gridNext = segmentStartTime + SEGMENT_DURATION;
        return block.timestamp > gridNext + GRID_GRACE ? block.timestamp : gridNext;
    }

    /// @dev Tell the game clock a segment just started. Gas-capped and
    ///      try/caught: a broken clock can never block settlement. The caller
    ///      must leave enough gas for the full stipend, so nobody can starve
    ///      the signal on purpose. A missed signal only keeps emissions frozen
    ///      longer (the clock cuts the stretch out at the next signal); it can
    ///      never pay out a stall.
    function _signalClock() internal {
        address c = activityClock;
        if (c == address(0)) return;
        if (gasleft() < CLOCK_SIGNAL_GAS + CLOCK_SIGNAL_GAS / 63 + 5_000) revert ClockSignalGas();
        try IActivityClockSignal(c).onSegmentStart{gas: CLOCK_SIGNAL_GAS}() {} catch {}
    }

    function _isInSettlementWindow() internal view returns (bool) {
        if (!gameStarted) return false;
        return _elapsedInSegment() >= INTERACTION_WINDOW;
    }

    // ─── Digit Window Derivation ──────────────────────────────────────────────

    /**
     * @notice Returns the current 6-char display.
     * @dev Past segments: locked digit. Current segment: live digit. Future: 0x00.
     */
    function getCurrentWindow() public view returns (bytes6 window) {
        bytes memory result = new bytes(6);
        for (uint256 i = 1; i <= SEGMENTS_PER_ROUND; i++) {
            uint8 idx = uint8(i - 1);
            if (segmentDigitLocked[i]) {
                // Locked digit — the jittered character the round will score
                result[idx] = segmentLockedChar[i];
            } else if (i == currentSegment) {
                // Live digit — current nudge state (pre-jitter)
                result[idx] = ALPHABET[segmentDigitCounter[i] % 36];
            } else {
                // Future digit — not yet active
                result[idx] = 0x00;
            }
        }
        window = bytes6(bytes(result));
    }

    /**
     * @notice Returns the locked digit for a specific segment.
     * @dev Returns 0x00 if segment hasn't been settled yet.
     */
    function getSegmentDigit(uint256 segment) external view returns (bytes1) {
        if (segmentDigitLocked[segment]) return segmentLockedChar[segment];
        if (segment > currentSegment) return 0x00;
        return ALPHABET[segmentDigitCounter[segment] % 36];
    }

    // ─── Settlement ───────────────────────────────────────────────────────────

    /**
     * @notice Settle the current segment once its interaction window elapsed.
     * @dev PERMISSIONLESS — the timing guard is what protects the game, not
     *      the caller: nothing about the outcome depends on who lands this
     *      transaction, so any wallet may unstick the game. The settler
     *      keeper keeps running as a liveness backstop, and nudgeScroll
     *      settles lazily too (see below), so the game can never stall in
     *      its settlement window while it is being used.
     */
    function settleSegment()
        external
        nonReentrant
        whenGameStarted
        whenNotRetired
    {
        _settleDueSegment();
    }

    /// @notice Per-segment VRF salt. Public so keepers/frontend can compute it
    ///         to drive rearmSegment (or a direct entropy.rerequest) on a stall.
    function saltFor(uint256 round, uint256 segment) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(round, segment));
    }

    /// @notice Replace a stalled VRF draw for the current segment. Permissionless
    ///         and safe: an unfulfilled draw has no knowable value, and the module
    ///         refuses once a draw has landed — so this can never reroll a result.
    function rearmSegment() external whenGameStarted whenNotRetired {
        entropy.rerequest(saltFor(currentRound, currentSegment));
    }

    /// @dev Shared by settleSegment() and the lazy path in nudgeScroll().
    ///      Callers hold the reentrancy guard.
    function _settleDueSegment() internal {
        if (settlementPaused) revert SettlementPaused();

        uint256 elapsed = _elapsedInSegment();
        if (elapsed < INTERACTION_WINDOW) {
            revert SegmentNotComplete(elapsed, INTERACTION_WINDOW);
        }

        // H1: arm → lock via VRF, mirroring the board. The segment's class is
        // frozen at arm time (nudges stop touching an armed segment — see
        // nudgeScroll), so the word can never be paired with a steered class.
        bytes32 salt = saltFor(currentRound, currentSegment);
        if (!entropy.isRequested(salt)) {
            // Snapshot the class at arm — the lock reads this, not the live
            // counter, so no post-arm nudge can steer the winning char's class.
            segmentArmedIsLetter[currentSegment] =
                (segmentDigitCounter[currentSegment] % 36) < 26;
            // Final segment: freeze the pot this round pays out (see armedPot).
            if (currentSegment == SEGMENTS_PER_ROUND) {
                armedPot = currentAccumulatedRewards;
            }
            // Arm: fire the draw now that the interaction window has closed. The
            // word is unknowable until its callback lands.
            uint256 reqId = entropy.requestFor(salt);
            emit SegmentArmed(currentRound, currentSegment, reqId);
            return;
        }
        if (!entropy.isReady(salt)) return; // armed, awaiting the VRF callback — no-op

        if (currentSegment < SEGMENTS_PER_ROUND) {
            // Lock from the VRF word and advance (grid mark, or lock time if later). The
            // incoming segment's counter is NOT reset: the meter is continuous —
            // each digit carries its value across segments and rounds.
            _lockCurrentSegment(salt);
            currentSegment++;
            segmentStartTime = _nextSegmentStart();
            _signalClock();
            emit SegmentAdvanced(currentRound, currentSegment, block.timestamp);
        } else {
            // Final segment — lock and settle round.
            _lockCurrentSegment(salt);
            _settleRound();
        }
    }

    function _settleRound() internal {
        uint256 round = currentRound;

        // Inflows credited after the final segment armed (recycled winnings,
        // lapse shares, LP fees, top-ups) are deferred to the next round: by
        // now the winning word may already be public. The pot only grows, so
        // the current value is never below the snapshot.
        uint256 deferred = currentAccumulatedRewards - armedPot;
        armedPot = 0;

        // 4th pot source: harvest active-escrow yield BEFORE the split so
        // this round's winners benefit from this round's accrual. The harvest
        // is internal to settlement (the vault's harvest is onlyTimbPrize), so
        // it stays in this round's pot.
        _harvestYield(round);

        bytes6 winningString = _buildWinningString();
        roundWinningString[round] = winningString;
        emit PositionFrozen(round, positionCounter, winningString);

        (address[] memory winners, uint256 winnerCount) =
            _findVerifiedWinners(round, winningString);

        _distributePotAndRecord(round, winners, winnerCount, deferred);

        // §14: tell the registry who won so it can push those tickets'
        // forfeiture anchor past the 2-round prize-claim window — a winner's
        // principal refund window starts only after the claim right is over.
        // Must precede onRoundSettled so this round's lapse sweep sees the
        // updated anchors. (winners is already trimmed to winnerCount.)
        if (winnerCount > 0) {
            IGameRegistry(gameRegistry).recordWinners(round, winners);
        }

        // H2: expiry + forfeiture for this round, and activation of the next
        // round's entrants, are NO LONGER run synchronously here. That
        // O(entrants) loop inside the settle tx let a sybil flood OOG-freeze
        // round advancement (and, via refund-gating, lock principal). The keeper
        // now drains them in bounded chunks AFTER settlement, via the registry's
        // paginated onRoundSettled(round, maxSteps) and activateRoundEntries.
        // recordWinners above (bounded by winnerCount) still runs first, so the
        // §14 forfeiture anchors are set before the keeper's forfeiture sweep.
        // Advancement below is now O(1) and cannot be blocked by entrant count.

        // O(1) SLOAD — never ABI-copy the (unbounded, sybil-floodable) entrant
        // array in the settle path, or a griefer can freeze settlement (H1).
        uint256 totalEntries =
            IGameRegistry(gameRegistry).roundEntrantsLength(round);

        emit RoundSettled(
            round,
            winningString,
            roundPotAmount[round],
            winnerCount,
            roundRemainder[round],
            totalEntries,
            block.timestamp
        );

        // Auto-queue next round. The meter NEVER clears: each segment resumes
        // from the JITTERED character it just scored, not its raw nudge counter.
        // So a round ending "KM3PQ7" leaves round N+1's segments starting on
        // K,M,3,P,Q,7 and nudging up from there — the pre-jitter continuity,
        // now linked to the actual winning char. The new round's first segment
        // starts like a plain segment advance: grid mark, or lock time if later.
        uint256 nextStart = _nextSegmentStart();
        currentRound++;
        currentSegment   = 1;
        segmentStartTime = nextStart;
        _signalClock();
        for (uint256 i = 1; i <= SEGMENTS_PER_ROUND; i++) {
            // Seed the new counter to the index of this round's locked char so
            // the live meter (ALPHABET[counter % 36]) opens on that exact char.
            segmentDigitCounter[i]  = _alphabetIndexOf(segmentLockedChar[i]);
            segmentDigitLocked[i]   = false;
            segmentLockedChar[i]    = 0x00; // jittered chars are per-round
            segmentArmedIsLetter[i] = false; // re-snapshotted at each arm
        }

        IGameRegistry(gameRegistry).setCurrentRound(currentRound);
        // H2: activation of currentRound's entrants is now keeper-driven (see the
        // note above) — permissionless activateRoundEntries(currentRound, chunk)
        // in bounded batches, so it can't block this O(1) advance.

        emit RoundStarted(currentRound, block.timestamp);
        emit SegmentAdvanced(currentRound, 1, block.timestamp);
    }

    /**
     * @dev Lock the current segment: freeze its character as the nudge-steered
     *      class mixed with the segment's VRF word (§13.2, H1). `entropyFor`
     *      returns keccak(word, salt) and reverts until the callback lands, so a
     *      segment can never lock early. Swaps still INFLUENCE the outcome by
     *      steering the class (letter ↔ digit), but nobody can AIM it: the class
     *      is frozen at arm time and the word is drawn afterward, unpredictable.
     *      This replaces the grindable blockhash(n-1) mix (H1) — a settler could
     *      grind blocks in the settlement window to snipe a char.
     */
    function _lockCurrentSegment(bytes32 salt) internal {
        uint256 mix = uint256(entropy.entropyFor(salt));
        // Class-preserving jitter (§13.2). The pre-jitter live char is
        // ALPHABET[counter % 36]: index 0-25 is a letter (A-Z), 26-35 a digit
        // (0-9). The locked char is jittered by the VRF word but stays in the
        // SAME class as the live char — so a player can aim the class by
        // nudging (letter ↔ digit), while the exact character within that
        // class remains unpredictable.
        // Class is the one SNAPSHOTTED at arm (not the live counter), so a nudge
        // landing between arm and lock cannot move it. Aiming happens before arm.
        bool    isLetter = segmentArmedIsLetter[currentSegment];
        uint256 base     = isLetter ? 0  : 26;           // A-Z start / 0-9 start
        uint256 size     = isLetter ? 26 : 10;           // class size

        // M1: unless governance has enabled "double letters", pick a
        // class-preserving char DISTINCT from every already-locked segment, so
        // the 6-char winning string is fully distinct — matching the entry
        // no-repeat rule. Both sides read the SAME flag (GameRegistry.
        // allowRepeatedChars), so entry space and outcome space never disagree:
        // a repeat winning string against a distinct-only entry rule would be
        // unmatchable (~36% of rounds unwinnable). When repeats are allowed the
        // raw class-preserving draw stands. Segments lock in order 1..6;
        // the draw is uniform over the free chars of the class (TS-051); a free
        // slot always exists (<= 5 earlier chars excluded, each class >= 10).
        bytes1 chosen = ALPHABET[base + (mix % size)];
        if (!IGameRegistry(gameRegistry).allowRepeatedChars()) {
            // TS-051: draw UNIFORMLY over the chars of the class that are not
            // yet locked. The earlier linear probe from `mix % size` slid a
            // start that hit a locked char forward to the next free one, so
            // the char after a run of locked chars absorbed every start on
            // that run (ABCDEF won 720x a flat letter string, 012345 109x a
            // fair digit draw). Count the free chars, draw an index over them
            // and walk to it: every free char owns exactly one index.
            uint256 takenMask;
            uint256 taken;
            for (uint256 sg = 1; sg < currentSegment; sg++) {
                if (!segmentDigitLocked[sg]) continue;
                bytes1 c = segmentLockedChar[sg];
                for (uint256 k = 0; k < size; k++) {
                    if (ALPHABET[base + k] != c) continue;
                    if (takenMask & (1 << k) == 0) { takenMask |= (1 << k); taken++; }
                    break;
                }
            }
            uint256 pick = mix % (size - taken);          // size > taken: <= 5 locked, class >= 10
            for (uint256 k = 0; k < size; k++) {
                if (takenMask & (1 << k) != 0) continue;
                if (pick == 0) { chosen = ALPHABET[base + k]; break; }
                pick--;
            }
        }
        segmentLockedChar[currentSegment]  = chosen;
        segmentDigitLocked[currentSegment] = true;
    }

    /**
     * @dev Build winning string from the 6 locked (jittered) segment chars.
     *      All six are locked by the time the round settles.
     */
    function _buildWinningString() internal view returns (bytes6) {
        bytes memory result = new bytes(6);
        for (uint256 i = 1; i <= SEGMENTS_PER_ROUND; i++) {
            result[i - 1] = segmentLockedChar[i];
        }
        return bytes6(bytes(result));
    }

    /// @dev Index of a character within ALPHABET — the inverse of the
    ///      ALPHABET[idx] mapping the live meter uses. A-Z → 0-25, 0-9 → 26-35.
    ///      Used at round rollover to seed the next round's counter from the
    ///      jittered winning char. Unrecognised bytes (e.g. an unlocked 0x00)
    ///      fall back to 0 so the segment simply reopens at the start.
    function _alphabetIndexOf(bytes1 c) internal pure returns (uint256) {
        uint8 b = uint8(c);
        if (b >= 0x41 && b <= 0x5A) return uint256(b) - 0x41;      // A-Z → 0-25
        if (b >= 0x30 && b <= 0x39) return uint256(b) - 0x30 + 26; // 0-9 → 26-35
        return 0;
    }


    /**
     * @dev Step 2 — dual-layer verification. Both verifyEntryExisted() AND
     *      verifyEntryValid() must pass before a candidate is counted as a
     *      winner. Never skip either layer.
     */
    function _findVerifiedWinners(uint256 round, bytes6 winningString)
        internal
        view
        returns (address[] memory winners, uint256 winnerCount)
    {
        address[] memory candidates =
            IGameRegistry(gameRegistry).getStringEntrants(round, winningString);

        address[] memory verified = new address[](candidates.length);

        for (uint256 i = 0; i < candidates.length; i++) {
            address candidate = candidates[i];

            // Layer 1: entry existed at round start
            (bool existed, bytes6 existedString) =
                IGameRegistry(gameRegistry).verifyEntryExisted(candidate, round);
            if (!existed) continue;
            if (existedString != winningString) continue;

            // Layer 2: entry still valid at settlement
            (bool valid, bytes6 validString) =
                IGameRegistry(gameRegistry).verifyEntryValid(candidate, round);
            if (!valid) continue;
            if (validString != winningString) continue;

            // Dedup: a wallet that replaced its entry to the SAME string can be
            // double-listed in stringEntrants and pass both layers twice. Count
            // it once, or winnerCount inflates and the extra per-winner share
            // strands permanently in gameUnclaimed_winningsPool.
            bool already = false;
            for (uint256 j = 0; j < winnerCount; j++) {
                if (verified[j] == candidate) { already = true; break; }
            }
            if (already) continue;

            verified[winnerCount++] = candidate;
        }

        winners = new address[](winnerCount);
        for (uint256 i = 0; i < winnerCount; i++) {
            winners[i] = verified[i];
        }
    }

    /**
     * @dev Step 3 — protocol cut, floor(x/n)*n pot split, snowball remainder,
     *      and bookkeeping. Only touches currentAccumulatedRewards /
     *      gameUnclaimed_winningsPool — never the GameRegistry entry escrow.
     */
    function _distributePotAndRecord(
        uint256 round,
        address[] memory winners,
        uint256 winnerCount,
        uint256 deferred
    ) internal {
        uint256 pot = currentAccumulatedRewards - deferred;
        uint256 perWinner;
        uint256 remainder;

        if (protocolCutBps > 0 && pot > 0) {
            uint256 cut = (pot * protocolCutBps) / 10_000;
            pot -= cut;
            protocolCutAccrued += cut;   // tracked; delivered via withdrawProtocolCut()
            protocolCutTotal   += cut;   // lifetime, monotonic
            emit ProtocolCutTaken(round, cut);
        }

        uint256 totalPaid = 0;
        remainder = pot;

        if (winnerCount > 0) {
            perWinner = pot / winnerCount;
            totalPaid = perWinner * winnerCount;
            remainder = pot - totalPaid;
        }

        for (uint256 i = 0; i < winnerCount; i++) {
            roundWinners[round].push(winners[i]);
        }

        roundPotAmount[round]       = pot;
        roundPerWinnerAmount[round] = perWinner;
        roundRemainder[round]       = remainder;

        gameUnclaimed_winningsPool += totalPaid;
        currentAccumulatedRewards   = remainder + deferred; // r + post-arm inflows roll to next round

        // Surface the carry so off-chain analytics can show how much the pot is
        // rolling forward. Accounting-only: the ETH already lives in PrizeEscrow,
        // so this is the settlement-time counterpart to the Deposited event that
        // real top-ups (seeds, yield harvest) fire.
        if (remainder > 0) emit PotCarried(round, remainder, winnerCount);
        if (deferred > 0) emit LateInflowDeferred(round, deferred);
    }

    /**
     * @dev Pull accrued active-escrow yield from the vault into the pot.
     *      try/catch + failure-tolerant vault: settlement can never brick
     *      on the yield path. Harvested ETH lands on this contract (vault
     *      pays msg-caller) and is forwarded straight into PrizeEscrow.
     */
    function _harvestYield(uint256 round) internal {
        if (yieldVault == address(0) || retired) return;
        // Isolate the vault call — a failing/misbehaving vault must not revert.
        try ITimbYieldVaultPrize(yieldVault).harvest() returns (uint256) {
        } catch {
            // Surface the swallowed failure so a mis-wired vault↔prize link
            // (harvest is onlyTimbPrize) is observable instead of silent.
            emit YieldHarvestFailed(round);
            return;
        }
        // M2: the deposit was previously INSIDE the try body, so if the vault
        // reported more than it actually forwarded, deposit{value:} reverted and
        // that revert propagated out — bricking settlement. Forward only what we
        // actually hold, keep the deposit in its own try/catch, and credit the
        // pot accounting only on a successful deposit.
        // TS-063: forward the whole balance, not just this harvest. receive()
        // takes ETH only from the vault and fundPot/addToPot forward msg.value
        // straight on, so any balance here is harvest that an earlier rejected
        // deposit left behind; sweeping it on every settlement, even one whose
        // own harvest is zero, is what makes the catch below self-heal.
        uint256 toDeposit = address(this).balance;
        if (toDeposit == 0) return;
        try IPrizeEscrow(prizeEscrow).deposit{value: toDeposit}() {
            currentAccumulatedRewards += toDeposit;
            emit YieldHarvested(round, toDeposit);
        } catch {
            // The escrow rejected the deposit: the pot is NOT credited (M2),
            // the ETH stays here, and the next successful settlement forwards
            // it with that round's harvest. The amount is everything stranded
            // so far, so a stall is visible rather than silent.
            emit YieldDepositFailed(round, toDeposit);
        }
    }

    // ─── Claims ───────────────────────────────────────────────────────────────

    function claimWinnings(uint256 round)
        external
        nonReentrant
        whenGameStarted
    {
        if (roundWinningString[round] == bytes6(0)) revert RoundNotSettled(round);
        if (hasClaimed[round][msg.sender]) revert AlreadyClaimed(msg.sender, round);
        // Claimable during rounds R+1 and R+2 only — 2 rounds flat from the
        // match, even if the winning ticket is deep in its expiry tail.
        if (currentRound > round + CLAIM_WINDOW_ROUNDS) revert ClaimWindowExpired(round);

        bool isWinner = false;
        address[] memory winners = roundWinners[round];
        for (uint256 i = 0; i < winners.length; i++) {
            if (winners[i] == msg.sender) { isWinner = true; break; }
        }
        if (!isWinner) revert NotAWinner(msg.sender, round);

        uint256 payout = roundPerWinnerAmount[round];
        if (payout == 0) revert ZeroAmount();

        hasClaimed[round][msg.sender] = true;
        gameUnclaimed_winningsPool -= payout;

        IPrizeEscrow(prizeEscrow).pay(msg.sender, payout, round);
        emit WinningsClaimed(msg.sender, round, payout);
    }

    /**
     * @notice Recycle unclaimed winnings from a round whose claim window has
     *         expired back into the live pot ("seeding from unclaimed
     *         rounds"). The ETH never left PrizeEscrow — this is pure
     *         bookkeeping between the unclaimed pool and the live pot.
     * @dev PERMISSIONLESS, same posture as settleSegment(): once the claim
     *      window is over the outcome is fixed regardless of caller, so the
     *      settler keeper (or anyone) may sweep instead of waiting on the
     *      owner. The window guard is the protection, not the caller.
     */
    function recycleUnclaimed(uint256 round) external {
        if (roundWinningString[round] == bytes6(0)) revert RoundNotSettled(round);
        // Claim window must be over (mirrors the claimWinnings deadline).
        if (currentRound <= round + CLAIM_WINDOW_ROUNDS) revert ClaimWindowExpired(round);
        if (roundRecycled[round]) revert AlreadyClaimed(address(0), round);
        roundRecycled[round] = true;

        uint256 perWinner = roundPerWinnerAmount[round];
        uint256 recycled  = 0;
        address[] memory winners = roundWinners[round];
        for (uint256 i = 0; i < winners.length; i++) {
            if (!hasClaimed[round][winners[i]]) {
                recycled += perWinner;
                hasClaimed[round][winners[i]] = true; // permanently forfeit
            }
        }
        if (recycled == 0) return;

        gameUnclaimed_winningsPool -= recycled;
        currentAccumulatedRewards  += recycled;
        emit UnclaimedRecycled(round, recycled);
    }

    // ─── Pot Funding ──────────────────────────────────────────────────────────

    function fundPot() external payable onlyOwner {
        if (msg.value == 0) revert ZeroAmount();
        currentAccumulatedRewards += msg.value;
        IPrizeEscrow(prizeEscrow).deposit{value: msg.value}();
        emit PotFunded(msg.value, msg.sender);
    }

    function addToPot() external payable {
        if (msg.value == 0) revert ZeroAmount();
        currentAccumulatedRewards += msg.value;
        IPrizeEscrow(prizeEscrow).deposit{value: msg.value}();
        emit PotFunded(msg.value, msg.sender);
    }

    /// @notice Deliver the accrued protocol cut (2% of each settled pot, held in
    ///         PrizeEscrow) to a revenue address. Fixes the prior path where the
    ///         cut was deducted from the pot but never paid out or accounted.
    /// @dev    CEI: the accumulator is zeroed before the external pay(); the pay
    ///         is the same TimbPrize-authorized escrow path used for winners.
    function withdrawProtocolCut(address to) external onlyOwner nonReentrant {
        if (to == address(0))         revert ZeroAddress();
        uint256 amount = protocolCutAccrued;
        if (amount == 0)              revert ZeroAmount();
        protocolCutAccrued = 0;
        IPrizeEscrow(prizeEscrow).pay(to, amount, currentRound);
        emit ProtocolCutWithdrawn(to, amount);
    }

    // ─── View: Round State ────────────────────────────────────────────────────

    /**
     * @notice Full live state for frontend. Includes per-segment digit counters
     *         and lock status so the UI can display locked vs live vs pending digits.
     */
    function getRoundState()
        external
        view
        returns (
            uint256 round,
            uint256 segment,
            uint256 segmentStart,
            uint256 counter,
            bytes6  currentWindow,
            uint256 pot,
            uint256 unclaimedPool,
            bool    inSettlement,
            uint256[6] memory digitCounters,
            bool[6]    memory digitLocked
        )
    {
        round         = currentRound;
        segment       = currentSegment;
        segmentStart  = segmentStartTime;
        counter       = positionCounter;
        currentWindow = getCurrentWindow();
        pot           = currentAccumulatedRewards;
        unclaimedPool = gameUnclaimed_winningsPool;
        inSettlement  = _isInSettlementWindow();

        for (uint256 i = 0; i < SEGMENTS_PER_ROUND; i++) {
            digitCounters[i] = segmentDigitCounter[i + 1];
            digitLocked[i]   = segmentDigitLocked[i + 1];
        }
    }

    function getRoundResult(uint256 round)
        external
        view
        returns (
            bytes6   winningString,
            uint256  potAmount,
            address[] memory winners,
            uint256  perWinner,
            uint256  remainder
        )
    {
        winningString = roundWinningString[round];
        potAmount     = roundPotAmount[round];
        winners       = roundWinners[round];
        perWinner     = roundPerWinnerAmount[round];
        remainder     = roundRemainder[round];
    }

    function timeRemainingInSegment() external view returns (uint256) {
        uint256 elapsed = _elapsedInSegment();
        if (elapsed >= INTERACTION_WINDOW) return 0;
        return INTERACTION_WINDOW - elapsed;
    }

    // ─── Owner: Config ────────────────────────────────────────────────────────

    function setSettler(address _settler) external onlyOwner {
        if (_settler == address(0)) revert ZeroAddress();
        settler = _settler;
        emit SettlerUpdated(_settler);
    }

    /// @notice Retire this prize at a migration. nudgeScroll, settleSegment
    ///         and rearmSegment are refused from here on and yield is no
    ///         longer harvested; claimWinnings, recycleUnclaimed and
    ///         withdrawProtocolCut stay live. Irreversible; idempotent.
    function retire() external onlyOwner {
        if (retired) return;
        retired = true;
        emit PrizeRetired();
    }

    function setRouter(address _router) external onlyOwner {
        if (_router == address(0)) revert ZeroAddress();
        router = _router;
        emit RouterSet(_router);
    }

    function setEligibleRegistry(address _registry) external onlyOwner {
        eligibleRegistry = _registry;
        emit EligibleRegistrySet(_registry);
    }

    function setGameRegistry(address _registry) external onlyOwner {
        if (_registry == address(0)) revert ZeroAddress();
        gameRegistry = _registry;
        emit GameRegistrySet(_registry);
    }

    /// @notice Wire the prize game's VRFEntropy module (H1). Set before startGame.
    function setEntropy(address _entropy) external onlyOwner {
        if (_entropy == address(0)) revert ZeroAddress();
        entropy = IVRFEntropy(_entropy);
        emit EntropySet(_entropy);
    }

    function setPrizeEscrow(address _escrow) external onlyOwner {
        if (_escrow == address(0)) revert ZeroAddress();
        prizeEscrow = _escrow;
        emit PrizeEscrowSet(_escrow);
    }

    /// @notice Set the game clock told at each segment start (address(0) = none).
    ///         Deploy an ActivityClock bound to this prize, set it here, then
    ///         point the emission contracts at it with their setActivityClock.
    function setActivityClock(address _clock) external onlyOwner {
        activityClock = _clock;
        emit ActivityClockSet(_clock);
    }

    /// @notice Set the yield vault (address(0) disables the yield source).
    function setYieldVault(address _vault) external onlyOwner {
        yieldVault = _vault;
        emit YieldVaultSet(_vault);
    }

    function setProtocolCutBps(uint256 _bps) external onlyOwner {
        if (_bps > 1000) revert ZeroAmount();
        protocolCutBps = _bps;
        emit ProtocolCutSet(_bps);
    }

    function pauseEntries()      external onlyOwner { entriesPaused    = true; }
    function unpauseEntries()    external onlyOwner { entriesPaused    = false; }
    function pauseSettlement()   external onlyOwner { settlementPaused = true; }
    function unpauseSettlement() external onlyOwner { settlementPaused = false; }

    /// @dev Accept ETH only from the yield vault (harvest in-flight) — it is
    ///      immediately forwarded to PrizeEscrow inside _harvestYield().
    receive() external payable {
        if (msg.sender != yieldVault) revert NotYieldVault();
    }

    /// @notice Sweep a stray ERC-20 (for example WETH sent instead of ETH).
    ///         This contract never custodies a token, so any ERC-20 balance
    ///         here is a mistake. ERC-20 only: ETH keeps its own, bounded exit.
    function recoverERC20(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (token == address(0) || to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        SafeERC20.safeTransfer(IERC20(token), to, amount);
        emit ERC20Recovered(token, to, amount);
    }
}
