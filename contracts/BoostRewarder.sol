// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import {IGameClock, GameClocked} from "./GameClock.sol";

/// @dev The two TimbBoostFarm views sync() reads (TS-074).
interface IBoostFarmView {
    function userInfo(uint256 pid, address user)
        external view returns (uint256 amount, uint256 rewardDebt, uint256 pending);
    function poolHooks(uint256 pid) external view returns (address[] memory);
}

/**
 * @title BoostRewarder
 * @notice Secondary emission stream for a TimbBoostFarm pool — pays ANY
 *         ERC-20 (e.g. WETH) on top of the farm's TIMBS emission.
 *
 * How it plugs in (see TimbBoostFarm's hook system):
 *   - Deploy one rewarder per (pool, token): BoostRewarder(farm, weth, window)
 *   - farm.addPoolHook(pid, rewarder) — the farm now mirrors every
 *     deposit/withdraw/claim/emergency into this contract.
 *   - sync(pid, stakers) for everyone already staked in the pool (from the
 *     farm's Deposit events), BEFORE funding. TS-074: an unsynced staker
 *     holds 0 shares, so once emission starts a dust depositor who synced
 *     first collects the whole stream until each real staker acts. The rate
 *     is 0 until the first notifyRewardAmount, so syncing first costs
 *     nothing and leaves a late dust depositor only a pro-rata share.
 *   - Fund with notifyRewardAmount(amount); emission self-targets over
 *     emissionWindow, exactly like the farm's TIMBS stream.
 *   - REPLACE the emitted token by calling retire() here, then removing this
 *     hook and adding another rewarder; ADD another token by attaching a
 *     second rewarder (the farm allows up to MAX_HOOKS_PER_POOL). Either
 *     way the new rewarder is attached, synced, then funded, as above.
 *   - TS-058: once the hook is removed nothing syncs shares again, so an
 *     unretired rewarder keeps streaming its reserve to the shares frozen at
 *     removal, stakers or not. retire() ends emission for good: accrued
 *     rewards stay claimable and the owner recovers the unowed reserve.
 *
 * Mirroring model:
 *   The farm passes `stakedAfter` — the user's authoritative pool balance
 *   after each action — so shares are SYNCED, not delta-tracked. A staker
 *   who was already in the pool before this rewarder attached starts
 *   earning at their first sync: their next farm interaction, or sync()
 *   (TS-074), which anyone can call while this rewarder is attached.
 *
 * Trust model:
 *   Only the farm can push shares (onlyFarm). sync() can only pull a
 *   staker's own farm balance, and only while attached and not retired. The farm's hook calls are
 *   try/catch-guarded on its side, so this contract can never block farm
 *   withdrawals even if misconfigured.
 */
contract BoostRewarder is Ownable, ReentrancyGuard, GameClocked {
    using SafeERC20 for IERC20;

    // ─── State ───────────────────────────────────────────────────────────────

    /// @notice The TimbBoostFarm allowed to sync shares.
    address public immutable farm;

    /// @notice The secondary reward token (e.g. WETH).
    IERC20 public immutable rewardToken;

    /// @notice Seconds the reserve is aimed over; retargets on claim/top-up.
    uint256 public emissionWindow;

    uint256 public rewardRatePerSecond;
    uint256 public periodFinish;
    uint256 public lastUpdateTime;
    uint256 public accRewardPerShare; // 1e18 fixed point

    /// @notice Reward reserve — received minus paid (stray transfers inert).
    uint256 public rewardReserve;

    /// @notice Accrued-but-unclaimed rewards across all stakers. Emission
    ///         streams against the FREE reserve (reserve − owed); at 99%
    ///         owed the rate retargets to zero and accrual stops until the
    ///         next top-up — accrued rewards always stay payable.
    uint256 public totalOwed;

    /// @notice TS-075: accrual not yet in the accumulator (its rounding
    ///         remainder), carried into the next update so stakers receive
    ///         it; committed like totalOwed when the rate is aimed.
    uint256 public accrualCarry;

    /// @notice Accrual halts when totalOwed ≥ 99% of rewardReserve.
    uint256 public constant SOLVENCY_STOP_BPS = 9_900;

    /// @notice Mirrored LP shares. Keyed (pid, user); attach ONE rewarder per
    ///         pool so totalShares stays a single pool's LP units.
    mapping(uint256 => mapping(address => uint256)) public shares;
    uint256 public totalShares;

    mapping(uint256 => mapping(address => uint256)) public rewardDebt;
    mapping(uint256 => mapping(address => uint256)) public pending;

    /// @notice Authorised funders (owner + epoch keeper).
    mapping(address => bool) public rewardNotifiers;

    /// @notice TS-058: set once by retire(); emission is over for good.
    bool public retired;

    // ─── Events ──────────────────────────────────────────────────────────────

    event Synced(uint256 indexed pid, address indexed user, uint256 sharesAfter);
    event Claimed(uint256 indexed pid, address indexed user, uint256 amount);
    event RewardNotified(address indexed notifier, uint256 amount, uint256 newRate);
    event RateRetargeted(uint256 reserve, uint256 newRate, uint256 periodFinish);
    event EmissionWindowSet(uint256 windowSeconds);
    event RewardNotifierSet(address indexed notifier, bool authorised);
    event Retired(uint256 owedAtRetire);

    // ─── Errors ──────────────────────────────────────────────────────────────

    error ZeroAmount();
    error ZeroAddress();
    error OnlyFarm();
    error NotAuthorised();
    error NoPendingRewards();
    error InsufficientRewardBalance(uint256 required, uint256 available);
    error RewarderRetired();
    error NotAttached(uint256 pid);

    modifier onlyFarm() {
        if (msg.sender != farm) revert OnlyFarm();
        _;
    }

    // ─── Constructor ─────────────────────────────────────────────────────────

    constructor(address _farm, address _rewardToken, uint256 _emissionWindow)
        Ownable(msg.sender)
    {
        if (_farm == address(0) || _rewardToken == address(0)) revert ZeroAddress();
        if (_emissionWindow == 0) revert ZeroAmount();
        farm           = _farm;
        rewardToken    = IERC20(_rewardToken);
        emissionWindow = _emissionWindow;
        rewardNotifiers[msg.sender] = true;
    }

    // ─── Accumulator ─────────────────────────────────────────────────────────

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 t = _gameNow(lastUpdateTime);
        return t < periodFinish ? t : periodFinish;
    }

    function _updateAcc() internal {
        uint256 applicable = lastTimeRewardApplicable();
        if (applicable > lastUpdateTime) {
            if (totalShares > 0) {
                uint256 elapsed = applicable - lastUpdateTime;
                // TS-075: book as owed only what the accumulator distributed.
                // Booking the full accrual while the accumulator floored it
                // let frequent updates (a low-decimal token over a large LP
                // supply) owe the whole reserve to nobody. The remainder is
                // carried into the next update instead of lost.
                uint256 accrued     = elapsed * rewardRatePerSecond + accrualCarry;
                uint256 inc         = accrued * 1e18 / totalShares;
                // TS-078: round owed UP. Stakers claim floor(shares * acc / 1e18)
                // over the summed accumulator, and floor(a) + floor(b) < floor(a + b),
                // so a floored owed total could fall a wei below what stakers can
                // claim and freeze the last claim after retire + recover. Rounding up
                // keeps sum(claimable) <= totalOwed. Still <= accrued, because
                // inc * totalShares <= accrued * 1e18.
                uint256 distributed = Math.ceilDiv(inc * totalShares, 1e18);
                accRewardPerShare += inc;
                totalOwed         += distributed;
                accrualCarry       = accrued - distributed;
            }
            lastUpdateTime = applicable;
        }
    }

    function _snapshot(uint256 pid, address user) internal {
        uint256 s = shares[pid][user];
        if (s > 0) {
            pending[pid][user] += (s * accRewardPerShare / 1e18) - rewardDebt[pid][user];
        }
    }

    // Streams the FREE reserve (reserve − owed); zero rate at ≥99% owed —
    // same solvency rule as TimbBoostFarm, accrued rewards stay payable.
    function _retarget() internal {
        if (retired) return; // TS-058: rate stays 0, period stays ended
        uint256 owedCap   = rewardReserve * SOLVENCY_STOP_BPS / 10_000;
        uint256 committed = totalOwed + accrualCarry; // TS-075: carry is streamed already
        uint256 free      = committed < owedCap ? rewardReserve - committed : 0;
        uint256 nowT        = _gameNow(lastUpdateTime);
        rewardRatePerSecond = free / emissionWindow;
        periodFinish        = nowT + emissionWindow;
        lastUpdateTime      = nowT;
        emit RateRetargeted(free, rewardRatePerSecond, periodFinish);
    }

    /**
     * @notice Pending secondary rewards for (pid, user) — view.
     */
    function pendingReward(uint256 pid, address user) external view returns (uint256) {
        uint256 acc = accRewardPerShare;
        if (totalShares > 0 && lastTimeRewardApplicable() > lastUpdateTime) {
            uint256 elapsed = lastTimeRewardApplicable() - lastUpdateTime;
            acc += (elapsed * rewardRatePerSecond + accrualCarry) * 1e18 / totalShares;
        }
        return pending[pid][user] + (shares[pid][user] * acc / 1e18) - rewardDebt[pid][user];
    }

    // ─── Farm hook (share sync) ──────────────────────────────────────────────

    /**
     * @notice TimbBoostFarm callback — syncs the user's mirrored shares to
     *         their authoritative post-action balance. Action code unused
     *         here (sync semantics cover all actions uniformly).
     */
    function onBoostAction(
        uint8   /* action */,
        uint256 pid,
        address user,
        uint256 /* amount */,
        uint256 stakedAfter
    ) external onlyFarm {
        _sync(pid, user, stakedAfter);
    }

    /**
     * @notice TS-074: sync stakers who were in the pool before this rewarder
     *         was attached. Each user's shares are set to their own farm
     *         balance, exactly as their next farm action would set them.
     *         Anyone may call it, but only while this rewarder is attached
     *         to `pid` and not retired: after removal nothing may re-arm
     *         frozen shares (TS-058).
     */
    function sync(uint256 pid, address[] calldata users) external {
        if (retired) revert RewarderRetired();
        address[] memory hooks = IBoostFarmView(farm).poolHooks(pid);
        bool attached;
        for (uint256 i = 0; i < hooks.length; i++) {
            if (hooks[i] == address(this)) { attached = true; break; }
        }
        if (!attached) revert NotAttached(pid);
        for (uint256 i = 0; i < users.length; i++) {
            (uint256 staked, , ) = IBoostFarmView(farm).userInfo(pid, users[i]);
            _sync(pid, users[i], staked);
        }
    }

    function _sync(uint256 pid, address user, uint256 stakedAfter) internal {
        _updateAcc();
        _snapshot(pid, user);

        uint256 before = shares[pid][user];
        if (stakedAfter != before) {
            totalShares = totalShares - before + stakedAfter;
            shares[pid][user] = stakedAfter;
        }
        rewardDebt[pid][user] = stakedAfter * accRewardPerShare / 1e18;
        emit Synced(pid, user, stakedAfter);
    }

    // ─── Claim ───────────────────────────────────────────────────────────────

    /**
     * @notice Claim accrued secondary rewards for pool `pid`. Retargets the
     *         emission to the post-claim reserve (same rule as the farm).
     */
    function claim(uint256 pid) external nonReentrant {
        _updateAcc();
        _snapshot(pid, msg.sender);

        uint256 reward = pending[pid][msg.sender];
        if (reward == 0) revert NoPendingRewards();
        if (reward > rewardReserve) {
            revert InsufficientRewardBalance(reward, rewardReserve);
        }

        pending[pid][msg.sender]    = 0;
        rewardDebt[pid][msg.sender] = shares[pid][msg.sender] * accRewardPerShare / 1e18;
        rewardReserve              -= reward;
        totalOwed = totalOwed > reward ? totalOwed - reward : 0;

        _retarget();

        rewardToken.safeTransfer(msg.sender, reward);
        emit Claimed(pid, msg.sender, reward);
    }

    // ─── Funding / config ────────────────────────────────────────────────────

    /**
     * @notice Top up the secondary reward reserve; retargets the rate.
     */
    function notifyRewardAmount(uint256 amount) external nonReentrant {
        if (!rewardNotifiers[msg.sender] && msg.sender != owner()) {
            revert NotAuthorised();
        }
        if (amount == 0) revert ZeroAmount();
        if (retired) revert RewarderRetired();

        _updateAcc();
        rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        rewardReserve += amount;
        _retarget();

        emit RewardNotified(msg.sender, amount, rewardRatePerSecond);
    }

    // Re-aims the rate over the new window immediately (see TimbBoostFarm note).
    function setEmissionWindow(uint256 windowSeconds) external onlyOwner {
        if (windowSeconds == 0) revert ZeroAmount();
        if (retired) revert RewarderRetired();
        _updateAcc();
        emissionWindow = windowSeconds;
        _retarget();
        emit EmissionWindowSet(windowSeconds);
    }

    /**
     * @notice Read time from an ActivityClock (address(0) = real time). Accrual
     *         is settled at the old source first, then the stored timestamps are
     *         shifted onto the new one, so switching neither pays out nor takes
     *         back anything. A clock that does not answer is refused.
     */
    function setActivityClock(address clock) external onlyOwner {
        _updateAcc();
        uint256 oldNow = _gameNow(lastUpdateTime);
        uint256 newNow = _firstRead(clock);
        activityClock  = IGameClock(clock);
        lastUpdateTime = _shiftTime(lastUpdateTime, oldNow, newNow);
        periodFinish   = _shiftTime(periodFinish, oldNow, newNow);
        emit ActivityClockSet(clock, oldNow, newNow);
    }

    function setRewardNotifier(address notifier, bool authorised) external onlyOwner {
        if (notifier == address(0)) revert ZeroAddress();
        rewardNotifiers[notifier] = authorised;
        emit RewardNotifierSet(notifier, authorised);
    }

    /**
     * @notice TS-058: end emission for good before removing this hook from
     *         the farm. Accrual is settled up to now and then stops, so the
     *         shares frozen at removal earn nothing more; rewards accrued
     *         before this stay claimable, and the unowed reserve becomes
     *         recoverable through recoverERC20.
     */
    function retire() external onlyOwner {
        if (retired) revert RewarderRetired();
        _updateAcc();
        retired             = true;
        accrualCarry        = 0; // TS-075: never distributed now; recoverable
        rewardRatePerSecond = 0;
        uint256 nowT        = _gameNow(lastUpdateTime);
        periodFinish        = nowT;
        lastUpdateTime      = nowT;
        emit Retired(totalOwed);
    }

    /**
     * @notice Owner recovers stray tokens; the reward token only above the
     *         tracked reserve, or, once retired, above what is still owed.
     */
    function recoverERC20(address token, uint256 amount) external onlyOwner {
        if (token == address(rewardToken)) {
            uint256 locked = retired ? totalOwed : rewardReserve;
            uint256 recoverable = rewardToken.balanceOf(address(this)) - locked;
            if (amount > recoverable) {
                revert InsufficientRewardBalance(amount, recoverable);
            }
        }
        if (token == address(rewardToken) && retired) {
            // Keep the reserve equal to what is still owed after recovery,
            // so claims keep checking against the real remaining balance.
            uint256 bal = rewardToken.balanceOf(address(this)) - amount;
            if (rewardReserve > bal) rewardReserve = bal;
        }
        IERC20(token).safeTransfer(owner(), amount);
    }
}
