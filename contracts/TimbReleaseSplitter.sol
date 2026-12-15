// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import {IERC20}    from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title  TimbReleaseSplitter
 * @notice Fixed, owner-less split of every TimbReleaseVault tranche.
 *
 *         Deployed as the vault's `treasury` recipient. The vault releases
 *         matured TIMBS here; anyone can then call distribute(), which sends
 *         the whole TIMBS balance to four destinations in shares fixed at
 *         deploy. Nobody decides anything when a tranche releases, and the
 *         split cannot change: no owner, no setters, no upgrade path.
 *
 *         Destinations (each is its own contract or wallet; what happens after
 *         the transfer is that destination's job, not this one's):
 *           rewardReserve  the reserve the epoch waterfall draws from, at a
 *                          capped pace. Pacing lives there.
 *           liquidity      liquidity depth, paired only with treasury ETH from
 *                          fee inflow, never with prize-pot ETH.
 *           heldReserve    spendable only through a governance vote with a
 *                          timelock (this address is that timelock). It also
 *                          receives the rounding remainder, so nothing strands.
 *           faucet         faucet budget for later eras.
 *
 *         Only TIMBS is handled. ETH is refused (no receive/fallback); any
 *         other token sent here by mistake stays here.
 *
 *         DESIGN STUB — UNAUDITED, NOT DEPLOYED. Audit together with
 *         TimbReleaseVault before mainnet.
 */
contract TimbReleaseSplitter {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;

    IERC20  public immutable timbs;

    address public immutable rewardReserve;
    address public immutable liquidity;
    address public immutable heldReserve;
    address public immutable faucet;

    uint256 public immutable rewardBps;
    uint256 public immutable liquidityBps;
    uint256 public immutable heldBps;
    uint256 public immutable faucetBps;

    /// @notice Total TIMBS this contract has passed on, across all calls.
    uint256 public totalDistributed;

    event Distributed(uint256 amount, uint256 toReward, uint256 toLiquidity, uint256 toHeld, uint256 toFaucet);

    constructor(
        IERC20  _timbs,
        address _rewardReserve, uint256 _rewardBps,
        address _liquidity,     uint256 _liquidityBps,
        address _heldReserve,   uint256 _heldBps,
        address _faucet,        uint256 _faucetBps
    ) {
        require(address(_timbs) != address(0), "timbs=0");
        require(_rewardReserve != address(0) && _liquidity != address(0)
             && _heldReserve   != address(0) && _faucet    != address(0), "recipient=0");
        // Four different destinations, none of them this contract: a typo that
        // repeats an address would otherwise silently merge two shares forever.
        require(_rewardReserve != _liquidity && _rewardReserve != _heldReserve && _rewardReserve != _faucet
             && _liquidity     != _heldReserve && _liquidity   != _faucet
             && _heldReserve   != _faucet, "recipients not distinct");
        require(_rewardReserve != address(this) && _liquidity != address(this)
             && _heldReserve   != address(this) && _faucet    != address(this), "recipient=self");
        require(_rewardBps + _liquidityBps + _heldBps + _faucetBps == BPS, "shares != 100%");

        timbs         = _timbs;
        rewardReserve = _rewardReserve; rewardBps    = _rewardBps;
        liquidity     = _liquidity;     liquidityBps = _liquidityBps;
        heldReserve   = _heldReserve;   heldBps      = _heldBps;
        faucet        = _faucet;        faucetBps    = _faucetBps;
    }

    /// @notice Split the whole TIMBS balance by the fixed shares.
    ///         Permissionless: anyone can push released supply through.
    function distribute() external returns (uint256 amount) {
        amount = timbs.balanceOf(address(this));
        require(amount > 0, "nothing to split");

        uint256 toReward    = amount * rewardBps    / BPS;
        uint256 toLiquidity = amount * liquidityBps / BPS;
        uint256 toFaucet    = amount * faucetBps    / BPS;
        uint256 toHeld      = amount - toReward - toLiquidity - toFaucet; // heldBps share + rounding remainder

        totalDistributed += amount;
        emit Distributed(amount, toReward, toLiquidity, toHeld, toFaucet);

        if (toReward    > 0) timbs.safeTransfer(rewardReserve, toReward);
        if (toLiquidity > 0) timbs.safeTransfer(liquidity,     toLiquidity);
        if (toHeld      > 0) timbs.safeTransfer(heldReserve,   toHeld);
        if (toFaucet    > 0) timbs.safeTransfer(faucet,        toFaucet);
    }
}
