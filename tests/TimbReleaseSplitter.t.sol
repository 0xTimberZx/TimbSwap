// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TimbReleaseSplitter} from "../contracts/TimbReleaseSplitter.sol";
import {TimbReleaseVault, IRoundOracle} from "../contracts/TimbReleaseVault.sol";

contract MockTIMBS is ERC20 {
    constructor() ERC20("TIMBS", "TIMBS") {}
    function mint(address to, uint256 a) external { _mint(to, a); }
}

contract MockRounds is IRoundOracle {
    uint256 public cumulativeRounds;
    function set(uint256 r) external { cumulativeRounds = r; }
}

/**
 * @title TimbReleaseSplitter — fixed split of release-vault tranches
 * @notice The shares here are test values only; the real split is set at
 *         deploy. Covered: constructor guards, exact shares with the rounding
 *         remainder going to the held reserve, conservation under fuzzing,
 *         permissionless distribute, ETH refused, and the full path from
 *         TimbReleaseVault milestones through the splitter.
 */
contract TimbReleaseSplitterTest is Test {
    MockTIMBS timbs;
    TimbReleaseSplitter s;

    address reward = address(0xA11);
    address liq    = address(0xA12);
    address held   = address(0xA13);
    address fau    = address(0xA14);
    address anyone = address(0x5712A);

    uint256 constant R_BPS = 4000;
    uint256 constant L_BPS = 3000;
    uint256 constant H_BPS = 2000;
    uint256 constant F_BPS = 1000;

    function setUp() public {
        timbs = new MockTIMBS();
        s = _deploy(R_BPS, L_BPS, H_BPS, F_BPS);
    }

    function _deploy(uint256 r, uint256 l, uint256 h, uint256 f) internal returns (TimbReleaseSplitter) {
        return new TimbReleaseSplitter(IERC20(address(timbs)), reward, r, liq, l, held, h, fau, f);
    }

    // ── construction ──

    function test_ConstructorStoresSplit() public view {
        assertEq(s.rewardReserve(), reward);
        assertEq(s.liquidity(), liq);
        assertEq(s.heldReserve(), held);
        assertEq(s.faucet(), fau);
        assertEq(s.rewardBps() + s.liquidityBps() + s.heldBps() + s.faucetBps(), 10_000);
    }

    function test_RevertWhen_SharesNotWhole() public {
        vm.expectRevert(bytes("shares != 100%"));
        _deploy(4000, 3000, 2000, 999);
        vm.expectRevert(bytes("shares != 100%"));
        _deploy(4000, 3000, 2000, 1001);
    }

    function test_RevertWhen_ZeroToken() public {
        vm.expectRevert(bytes("timbs=0"));
        new TimbReleaseSplitter(IERC20(address(0)), reward, R_BPS, liq, L_BPS, held, H_BPS, fau, F_BPS);
    }

    function test_RevertWhen_ZeroRecipient() public {
        vm.expectRevert(bytes("recipient=0"));
        new TimbReleaseSplitter(IERC20(address(timbs)), reward, R_BPS, address(0), L_BPS, held, H_BPS, fau, F_BPS);
    }

    function test_RevertWhen_RecipientRepeated() public {
        vm.expectRevert(bytes("recipients not distinct"));
        new TimbReleaseSplitter(IERC20(address(timbs)), reward, R_BPS, liq, L_BPS, reward, H_BPS, fau, F_BPS);
    }

    function test_RevertWhen_RecipientIsSplitter() public {
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(bytes("recipient=self"));
        new TimbReleaseSplitter(IERC20(address(timbs)), reward, R_BPS, liq, L_BPS, held, H_BPS, next, F_BPS);
    }

    // ── distribute ──

    function test_DistributeExactShares() public {
        timbs.mint(address(s), 25_000_000e18);
        vm.prank(anyone); // permissionless
        uint256 amt = s.distribute();
        assertEq(amt, 25_000_000e18);
        assertEq(timbs.balanceOf(reward), 10_000_000e18);
        assertEq(timbs.balanceOf(liq),     7_500_000e18);
        assertEq(timbs.balanceOf(held),    5_000_000e18);
        assertEq(timbs.balanceOf(fau),     2_500_000e18);
        assertEq(timbs.balanceOf(address(s)), 0);
        assertEq(s.totalDistributed(), 25_000_000e18);
    }

    function test_RoundingRemainderGoesToHeld() public {
        timbs.mint(address(s), 7); // 40% of 7 = 2.8 → 2, 30% → 2, 10% → 0
        s.distribute();
        assertEq(timbs.balanceOf(reward), 2);
        assertEq(timbs.balanceOf(liq), 2);
        assertEq(timbs.balanceOf(fau), 0);
        assertEq(timbs.balanceOf(held), 3, "held gets its share plus the remainder");
        assertEq(timbs.balanceOf(address(s)), 0);
    }

    function test_RevertWhen_NothingToSplit() public {
        vm.expectRevert(bytes("nothing to split"));
        s.distribute();
    }

    function test_EmitsDistributed() public {
        timbs.mint(address(s), 1000e18);
        vm.expectEmit(address(s));
        emit TimbReleaseSplitter.Distributed(1000e18, 400e18, 300e18, 200e18, 100e18);
        s.distribute();
    }

    function test_ZeroShareSkipsTransfer() public {
        TimbReleaseSplitter z = _deploy(5000, 0, 5000, 0);
        timbs.mint(address(z), 100e18);
        z.distribute();
        assertEq(timbs.balanceOf(liq), 0);
        assertEq(timbs.balanceOf(fau), 0);
        assertEq(timbs.balanceOf(reward) + timbs.balanceOf(held), 100e18);
    }

    function test_RefusesEth() public {
        vm.deal(anyone, 1 ether);
        vm.prank(anyone);
        (bool ok,) = address(s).call{value: 1 ether}("");
        assertFalse(ok, "ETH must be refused");
    }

    function testFuzz_ConservesAndSplits(uint256 amount, uint256 r, uint256 l, uint256 f) public {
        amount = bound(amount, 1, 1e30);
        r = bound(r, 0, 10_000);
        l = bound(l, 0, 10_000 - r);
        f = bound(f, 0, 10_000 - r - l);
        uint256 h = 10_000 - r - l - f;
        TimbReleaseSplitter z = _deploy(r, l, h, f);
        timbs.mint(address(z), amount);
        z.distribute();

        uint256 gotR = timbs.balanceOf(reward);
        uint256 gotL = timbs.balanceOf(liq);
        uint256 gotH = timbs.balanceOf(held);
        uint256 gotF = timbs.balanceOf(fau);
        assertEq(gotR + gotL + gotH + gotF, amount, "every token accounted for");
        assertEq(timbs.balanceOf(address(z)), 0, "nothing left behind");
        assertEq(gotR, amount * r / 10_000);
        assertEq(gotL, amount * l / 10_000);
        assertEq(gotF, amount * f / 10_000);
        assertGe(gotH, amount * h / 10_000);
        // Three shares round down (each loses < 1 wei) and so does the held
        // share's own expectation, so the held reserve gains at most 3 wei.
        assertLe(gotH - amount * h / 10_000, 3, "remainder is at most rounding dust");
    }

    // ── with the release vault ──

    function test_VaultTranchesFlowThroughSplit() public {
        MockRounds rounds = new MockRounds();
        TimbReleaseVault vault = new TimbReleaseVault(IERC20(address(timbs)), address(s), rounds, 50_000_000e18);
        timbs.mint(address(vault), 50_000_000e18);

        rounds.set(999);
        vm.expectRevert(bytes("nothing matured"));
        vault.release();

        // Round 1,000: half of 50M.
        rounds.set(1000);
        vm.prank(anyone);
        vault.release();
        vm.prank(anyone);
        s.distribute();
        assertEq(timbs.balanceOf(reward), 10_000_000e18);
        assertEq(timbs.balanceOf(liq),     7_500_000e18);
        assertEq(timbs.balanceOf(held),    5_000_000e18);
        assertEq(timbs.balanceOf(fau),     2_500_000e18);

        // Nobody called release at 2,000; at 4,000 both tranches arrive at once
        // (12.5M + 6.25M) and split the same way.
        rounds.set(4000);
        vault.release();
        s.distribute();
        assertEq(s.totalDistributed(), 43_750_000e18);
        assertEq(timbs.balanceOf(reward), 17_500_000e18);
        assertEq(timbs.balanceOf(liq),    13_125_000e18);
        assertEq(timbs.balanceOf(held),    8_750_000e18);
        assertEq(timbs.balanceOf(fau),     4_375_000e18);
        assertEq(vault.lockedRemaining(), 6_250_000e18);
        assertEq(timbs.balanceOf(address(s)), 0);
    }
}
