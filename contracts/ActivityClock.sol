// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import {IGameClock} from "./GameClock.sol";

interface ISegmentClockSource {
    function segmentStartTime() external view returns (uint256);
}

/**
 * @title ActivityClock
 * @notice Game time for the emission contracts. Rewards should flow while the
 *         game is moving, not while it sits stuck between segments.
 *
 *   - Runs with real time while a segment is live.
 *   - Freezes LIVE_SPAN (59:59) after the current segment started if no new
 *     segment has started.
 *   - When TimbPrize starts the next segment it calls onSegmentStart(), and
 *     the clock resumes from the second it froze. The stalled stretch is cut
 *     out for good: game time never jumps forward and never goes backwards.
 *
 *   A healthy game loses only the gap between 59:59 and each lock (a second
 *   or two per segment). A slow VRF word or a stuck keeper pauses emissions
 *   until the game moves again; emission windows measured in game time are
 *   pushed back by the same amount, so their full budget is still paid.
 *
 *   Bound to one TimbPrize for life. A new prize generation gets a new clock,
 *   and the emission contracts are re-pointed with setActivityClock.
 *
 *   No owner, no funds, no admin switches.
 */
contract ActivityClock is IGameClock {
    /// @notice Live span of a segment: freeze this long after it started.
    uint256 public constant LIVE_SPAN = 59 minutes + 59 seconds;

    /// @notice The game whose segments drive this clock.
    address public immutable prize;

    /// @notice Wall time at which the clock freezes unless a new segment starts.
    uint256 public cap;

    /// @notice Total stalled seconds cut out of game time so far.
    uint256 public deadTime;

    event SegmentSignalled(uint256 segmentStart, uint256 cap, uint256 stalledSeconds);

    error NotPrize();
    error ZeroAddress();

    constructor(address _prize) {
        if (_prize == address(0)) revert ZeroAddress();
        prize = _prize;
        uint256 s = ISegmentClockSource(_prize).segmentStartTime();
        // A game that has not started yet reads as frozen from deploy.
        cap = s == 0 ? block.timestamp : s + LIVE_SPAN;
    }

    /// @inheritdoc IGameClock
    function gameTime() external view returns (uint256) {
        uint256 t = block.timestamp;
        if (t > cap) t = cap;
        return t - deadTime;
    }

    /// @notice True while the current segment is inside its live span.
    function isLive() external view returns (bool) {
        return block.timestamp < cap;
    }

    /// @notice Called by TimbPrize each time it starts a segment (startGame,
    ///         segment advance, round rollover). Cuts out any stall since the
    ///         freeze and re-arms the freeze 59:59 after the new segment start.
    function onSegmentStart() external {
        if (msg.sender != prize) revert NotPrize();
        uint256 t = block.timestamp;
        uint256 stalled;
        if (t > cap) {
            stalled = t - cap;
            deadTime += stalled;
        }
        // The new start can sit a little in the past (a lock inside the grid
        // grace anchors to the 60:00 mark) or a few seconds in the future (a
        // lock inside the 59:45-60:00 intermission). Either way the freeze is
        // 59:59 after it; game time stays continuous across the switch.
        uint256 s = ISegmentClockSource(prize).segmentStartTime();
        cap = s + LIVE_SPAN;
        emit SegmentSignalled(s, cap, stalled);
    }
}
