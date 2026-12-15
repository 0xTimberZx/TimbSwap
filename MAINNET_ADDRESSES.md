# TimbSwap — Mainnet Address Ledger (Arbitrum One, chain 42161)

Canonical record of deployed mainnet contracts. Two-phase deploy: **Phase 1
(DeployCore)** = the standalone DEX; **Phase 2 (DeployGame)** = TIMBS + the prize
game + incentive layer, attached to the Phase-1 DEX. See
`dev-docs/MAINNET_DEPLOY_RUNBOOK.md` for the full procedure.

> **Status (15 December 2026).** Entries marked live below are the September
> deployments. The capped-beta deploy (`scripts/DeployBeta.s.sol`) has not run
> yet. It deploys every contract a player's funds pass through fresh from the
> audited commit: escrow, treasury, factory, eligible registry, yield vault,
> router, game registry, prize, entropy and faucet, plus the three nudge pairs
> on the new factory. The Phase 1 and Phase 2 copies predate the current source
> and the audit freeze commit; they are left in place (the Phase 2 game never
> started) and the Phase 1 router is paused. This table is updated with the new
> addresses when the deploy runs.

> Addresses here are public on-chain facts. No keys, RPC URLs, or secrets belong
> in this file.

---

## Phase 1 — DeployCore (standalone DEX) ✅ LIVE

Deployed 2026-09-11. 3 transactions, ~0.00011 ETH total. Both contracts verified
on Sourcify (`exact_match`).

| Contract | Address | Notes |
|---|---|---|
| **TimbSwapFactory** | `0x60d4f18fe205c0ed38507a8fbf89aaa1bd2ce183` | `router()` → Router (wired) |
| **TimbSwapRouter** | `0x4f33df838c0d357c7f1a44ffb5ee0fc49a62b5fe` | `weth()` → WETH (immutable) |
| WETH (canonical, not deployed by us) | `0x82aF49447D8a07e3bd95BD0d56f35241523fBab1` | Arbitrum One WETH9 |

Post-deploy sanity (both confirmed):
- `Router.weth()` == canonical WETH ✓
- `Factory.router()` == TimbSwapRouter ✓

First real swap deferred to the Phase-2 TIMBS/WETH pair (no throwaway smoke pair).

---

## Phase 2 — DeployGame (TIMBS + game + incentives) — ✅ LIVE

Deployed 2026-09-11, verified on Sourcify (`exact_match`, all 14 contracts).
Token set: native ETH (WETH) + TIMBS only. VRF: native payment, 2-gwei lane.
Addresses below are the authoritative `run-latest.json` deployment records.

| Contract | Address |
|---|---|
| TIMBSToken | `0x44bc0ab521191e839c3cb5bb20c9d044c8471ea1` |
| PrizeEscrow | `0xa9355021cef39be7b67fb81a1c91df53fce0dd32` |
| EligibleTokenRegistry | `0x0fd3777190380a12f106f57c67913f7159bc8c34` |
| GameRegistry | `0x8c40ed0cce3585b694a45106314b09dff4e04137` |
| TimbPrize | `0x70e7c0c1470a5d79728cd5676940883e981365ed` |
| Prize VRFEntropy | `0x862aa09cbdeb0d7b003b66773304c996ede7c4b9` |
| TimbYieldVault | `0x73a33dbe76908cb2b05055931258878b0ae9b3cc` |
| TimbStaking | `0xed8d6d5fe6eedcd173dbc09ef9b6474e4f155a83` |
| TimbFarm | `0x1cb001784bc085fea2873782c1a0e71f4208a91f` |
| TimbLockVault | `0x6bdc48bb03ecedf958a5163d34d47c23655b461c` |
| TimbTreasury | `0xee3e403fa75ef3b17f4763880e019ad606837834` |
| TimbGovernance | `0x26d1e27132d1d5cdb449d641938c7da26cd5be63` |
| TimelockController | `0x13e227499b2ce81da39179d113304fa4367efe7a` |
| TIMBS/WETH pair | `0x6103c1145a0090ec0e39e9e75e6efb3c0099b86f` |

VRF subscription (native-funded), Prize VRFEntropy added as consumer:
`72983366175497031969234161895668664021089442402555517736315009804992223907473`

> Post-deploy sequence still pending: on-chain wiring-matrix verification (runbook
> §4), fund/seed (§3), then `startGame`, then ownership handoff (§6).

---

## Airdrop distributor (capped-beta reward) — ✅ LIVE

Deployed 2026-09-15. The mainnet sink for the cross-chain TIMB airdrop: an
eligible **testnet** faucet claim is bridged off-chain by the dispatcher, which
calls `distribute()` here to send real TIMB from a small pre-funded float. See
`contracts/TimbAirdropDistributor.sol` and the private `dev-docs/MAINNET_AIRDROP_SPEC.md`.

| Contract | Address | Notes |
|---|---|---|
| **TimbAirdropDistributor** | `0x955e5800245164EC4DCd1da9062115bBdA132c83` | Deploy tx `0x3436fe14…3d5a9b2`, block 505442198. **UNAUDITED stub, built before the TS-047 and TS-054 fixes; paused until it is redeployed from the fixed source for the TIMBS launch.** `amountPerClaim` 1 TIMB · `totalCap` = `perRoundCap` = 10,000 TIMB · this build takes the round from the dispatcher, so one claim per address holds only while the dispatcher passes round 1 (policy, not enforced on-chain; the fixed source makes the round owner-set, TS-047). `owner` = Safe `0xFbcD…79F9` · `dispatcher` = `0x77F434D288Ca29a322ae4C947Ae3ae6a04e29921` (hot key, gas only) · `guardian` = Treasury Wallet `0xc701…6C30` since 22 Oct (was the deployer; in this build the guardian can also lift a pause, TS-054). Float: 1,000 TIMB from the Safe, 2 TIMB distributed. |

> **Value-at-risk:** the pre-funded float (1,000 TIMB, topped up in tranches ≤ 10 %
> of cap) is the only asset here. `SECURITY.md` lists this contract in scope
> (T3 duplicate/round-cap, T4 float drain/`totalCap`/gate bypass); the
> capped-beta guardrails carry the lever table with the on-chain values
> confirmed.

> **GasFaucet (capped beta, not deployed yet).** The capped-beta deploy
> (`scripts/DeployBeta.s.sol`) deploys a fresh `GasFaucet` on Arbitrum One with
> the rest of the beta contracts; its address is added here, and to
> `config.mainnet.js` `ADDRESSES.GasFaucet`, when the deploy runs. Beta settings:
> 0.00001 ETH to the wallet and 0.00001 ETH to the pot per claim; one claim per
> 24 hours per wallet with an active ticket, plus one extra claim per settled
> round that the dispatcher can grant to a top trader (`grantReset`); a 1.5 ETH
> cap on total ETH paid out, which the owner can change (`setEthCap`); and the
> TIMBS leg off (cap 0, paused). It pays claims from its own ETH reserve, funded
> by a plain transfer, and holds no role on the treasury. The dispatcher is a
> fresh mainnet hot key; the deploy refuses the Sepolia keys exposed on 22
> October. In the audit's light-review scope for the ETH beta.
>
> The **Arbitrum Sepolia** keep-alive faucet is a separate testnet contract; its
> address lives in `config.js` `ADDRESSES.GasFaucet`, not in this ledger.

---

## Ownership / governance

| Item | Value | Status |
|---|---|---|
| Deployer | burner (gas-only; owns nothing after handoff) | — |
| Gnosis Safe / multisig (`GOV_MULTISIG`) | `0xFbcD2D0581a54cEE87Ab2693B9E9b7dCC19c79F9` (2-of-3) | ✅ set (timelock proposer/executor) |
| TimelockController | `0x13e227499b2ce81da39179d113304fa4367efe7a` | ✅ deployed |
| Game treasury / sink / initial TIMBS mint (`DeployGame`) | `0xFbcD2D0581a54cEE87Ab2693B9E9b7dCC19c79F9` (the Safe) | ✅ set |
| DEX fee recipients: Factory `feeTo`, Router `treasury` | Set at the 2026-09-11 core deploy (`DeployCore`), separately from the row above. Read live with `feeTo()` / `treasury()` | ⏳ the beta deploy's new factory and router pay the new treasury (below) |
| Ownership handoff → timelock | every owned contract (Ownable2Step, except VRFEntropy: one-step `Ownable`, so its `transferOwnership` is final at once) | ⏸ deferred to the TIMBS launch (decided 2026-10-30): through the capped beta the team keeps the keys, so an emergency pause is not held up by the timelock delay. The solvency watchdog (`scripts/solvency-watch.js`) alerts the owner to pause |

**Read it back from the chain** before editing this table, after each
`acceptOwnership` batch, and once the handoff is done:

```sh
R1=https://arb1.arbitrum.io/rpc sh scripts/ownership-readback.sh                # before / during
R1=https://arb1.arbitrum.io/rpc HANDOFF_DONE=1 sh scripts/ownership-readback.sh # after §6
```

It reads `owner()` / `pendingOwner()` of every contract above, `feeTo()` and
`treasury()`, the timelock's delay and the Safe's roles, and the delay-free
roles. It signs nothing. Add the beta's new contracts with `EXTRA`, and pin the
fee recipient with `FEE_TO_EXPECT`; see the script header.

Factory `feeTo` and Router `treasury` are owner-mutable (`setFeeTo` /
`setTreasury`), so the fee recipient can be repointed and ultimately governed by
the timelock after handoff.

The live factory and router above predate the current source (the router has
no `protocolFeeBps`, for example). The beta deploy (`scripts/DeployBeta.s.sol`)
deploys a new factory whose `feeTo` is the new `TimbTreasury`, a new router on
it that pays the same treasury, and pauses the old router. The old factory and
its pairs are left as they are; liquidity in them can still be removed. Its
final checks refuse to pass unless `factory.router()`, `factory.feeTo()` and
the new router's `treasury()` all name the new contracts. This happens before the ownership
handoff, and this table is updated with the new addresses afterwards.
