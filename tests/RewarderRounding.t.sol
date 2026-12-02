// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/TimbBoostFarm.sol";
import "../contracts/BoostRewarder.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract RoundingToken is ERC20 {
    constructor(string memory n) ERC20(n, n) {}
    function mint(address to, uint256 a) external { _mint(to, a); }
}

/// TS-078: the TS-075 fix owed only floor(inc * totalShares / 1e18) per update
/// while each staker's claim is floor(shares * accRewardPerShare / 1e18) over
/// the summed accumulator. floor(a) + floor(b) < floor(a + b), so after two
/// updates a staker's claimable reward could exceed totalOwed by a wei. Once
/// the owner retired the rewarder and recovered everything above totalOwed,
/// the reserve equalled totalOwed and the last claim reverted for its whole
/// amount (InsufficientRewardBalance). Owed is now rounded up, so it always
/// covers what stakers can claim.
contract RewarderRoundingTest is Test {
    TimbBoostFarm farm;
    BoostRewarder rewarder;
    RoundingToken timbs;
    RoundingToken lp;
    RoundingToken reward;

    address alice = address(0xA11CE);
    address bob   = address(0xB0B);
    uint256 constant WINDOW = 86_400;
    uint256 constant FUND   = 86_400e18;   // rate is exactly 1e18 per second
    uint256 constant STAKE  = 0.7e18;      // 0.7e18 total shares: 1e18 / 0.7e18 is not exact

    function setUp() public {
        timbs  = new RoundingToken("TIMBS");
        lp     = new RoundingToken("LP");
        reward = new RoundingToken("RWD");
        farm = new TimbBoostFarm(address(timbs), WINDOW, address(0));
        farm.addPool(address(lp), 1);
        rewarder = new BoostRewarder(address(farm), address(reward), WINDOW);
        farm.addPoolHook(0, address(rewarder));

        _stake(alice, STAKE);
        reward.mint(address(this), FUND);
        reward.approve(address(rewarder), FUND);
        rewarder.notifyRewardAmount(FUND);
    }

    function _stake(address who, uint256 amt) internal {
        lp.mint(who, amt);
        vm.startPrank(who);
        lp.approve(address(farm), type(uint256).max);
        farm.deposit(0, amt);
        vm.stopPrank();
    }

    function _u(address a) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = a;
    }

    /// Two one-second updates at 1e18 per second over 0.7e18 shares.
    function _twoUpdates() internal {
        uint256 t = block.timestamp;
        t += 1; vm.warp(t); rewarder.sync(0, _u(alice));
        t += 1; vm.warp(t); rewarder.sync(0, _u(alice));
    }

    /// What the staker can claim never exceeds what the contract owes.
    function test_TS078_ClaimableNeverExceedsOwed() public {
        _twoUpdates();
        assertLe(rewarder.pendingReward(0, alice), rewarder.totalOwed(), "claimable <= owed");
    }

    /// The reported flow: retire, the owner recovers everything unowed, then
    /// the last staker must still be able to claim.
    function test_TS078_LastStakerClaimsAfterRetireAndRecover() public {
        _twoUpdates();
        rewarder.retire();
        uint256 recoverable = reward.balanceOf(address(rewarder)) - rewarder.totalOwed();
        rewarder.recoverERC20(address(reward), recoverable);

        uint256 owed = rewarder.pendingReward(0, alice);
        assertGt(owed, 0, "something to claim");
        vm.prank(alice);
        rewarder.claim(0); // reverts with InsufficientRewardBalance before the fix
        assertEq(reward.balanceOf(alice), owed, "paid in full");
    }

    /// Many small updates and several stakers: owed always covers the sum of
    /// claimable rewards, and the final staker can still claim after recovery.
    function test_TS078_ManyUpdatesManyStakers() public {
        _stake(bob, 0.3e18 + 7);
        uint256 t = block.timestamp;
        for (uint256 i = 0; i < 40; i++) {
            t += 1 + (i % 3);
            vm.warp(t);
            rewarder.sync(0, _u(alice));
        }
        uint256 sum = rewarder.pendingReward(0, alice) + rewarder.pendingReward(0, bob);
        assertLe(sum, rewarder.totalOwed(), "sum claimable <= owed");

        rewarder.retire();
        rewarder.recoverERC20(address(reward), reward.balanceOf(address(rewarder)) - rewarder.totalOwed());
        vm.prank(alice); rewarder.claim(0);
        vm.prank(bob);   rewarder.claim(0);
    }
}
