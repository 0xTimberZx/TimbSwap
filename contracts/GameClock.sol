// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

/// @notice Read side of the ActivityClock: game time in seconds. It runs with
///         real time while a game segment is live, freezes when the game
///         stalls, and never goes backwards.
interface IGameClock {
    function gameTime() external view returns (uint256);
}

/**
 * @title GameClocked
 * @notice Shared time source for the emission contracts (staking, LP farm,
 *         boost farm, boost rewarder, yield vault). With no clock set they
 *         use block.timestamp exactly as before. With a clock set they read
 *         game time, so a stalled game pays nothing and the emission window
 *         is pushed back by the stall (freeze and extend).
 *
 *         A clock can never block an exit or overpay: if it reverts, or reads
 *         below the caller's last checkpoint, the reader returns the
 *         checkpoint, which accrues nothing.
 *
 *         Wiring or unwiring a clock goes through the inheriting contract's
 *         setActivityClock, which checkpoints at the old time source and then
 *         shifts its stored timestamps by (new now - old now), so the switch
 *         neither pays out nor takes back anything.
 */
abstract contract GameClocked {
    /// @notice The ActivityClock this contract reads, or address(0) for real time.
    IGameClock public activityClock;

    event ActivityClockSet(address indexed clock, uint256 oldNow, uint256 newNow);

    /// @dev Current time on the active source. `floor` is the caller's last
    ///      checkpoint: a broken or lagging clock reads as that checkpoint.
    function _gameNow(uint256 floor) internal view returns (uint256) {
        IGameClock c = activityClock;
        if (address(c) == address(0)) return block.timestamp;
        try c.gameTime() returns (uint256 g) {
            // Game time never runs ahead of real time; a clock that claims
            // otherwise is capped, so it can never accelerate emissions.
            if (g > block.timestamp) g = block.timestamp;
            return g > floor ? g : floor;
        } catch {
            return floor;
        }
    }

    /// @dev First reading of a clock being wired in (address(0) = real time).
    ///      Reverts if the clock does not answer, so a dead clock is refused.
    function _firstRead(address clock) internal view returns (uint256) {
        if (clock == address(0)) return block.timestamp;
        uint256 g = IGameClock(clock).gameTime();
        return g > block.timestamp ? block.timestamp : g;
    }

    /// @dev Move a stored timestamp from the old time source to the new one.
    function _shiftTime(uint256 t, uint256 oldNow, uint256 newNow) internal pure returns (uint256) {
        if (newNow >= oldNow) return t + (newNow - oldNow);
        uint256 d = oldNow - newNow;
        return t > d ? t - d : 0;
    }
}
