# Security Policy & Bug Bounty

This policy is for the **capped beta** on **Arbitrum One**: real value live but
bounded, with privileged keys held by the team (no timelock delay, so an emergency
pause is immediate; the timelock handoff comes with the TIMBS launch), while an
independent audit is pending.

> **Status: not open yet.** The testnet bounty closed on 26 October 2026 at
> 23:59 UTC. The mainnet bounty opens when the capped beta launches; until then
> it accepts no paid reports. The terms below are the planned capped-beta
> terms; they are confirmed here and on the
> [Protocol page](https://timbswap.xyz/gov/#bounty) when it opens, and it opens
> only once the bounty wallet is funded. Security reports are still welcome on
> the channel below.

> **Report privately — do not open a public issue or exploit on mainnet.**
> Primary channel: **devhub@timbswap.xyz** (security-only inbox; put the
> contract name in the subject). A GitHub private advisory on this repo
> (Security → "Report a vulnerability") is also accepted whenever the repo is
> reachable; email is the channel that is always open.
> `devhub@` is for security reports only. Player support goes to `hello@timbswap.xyz`,
> partnerships and press to `marketing@timbswap.xyz`.

---

## How to report

1. Email the report to devhub@timbswap.xyz with: affected contract(s) +
   address, a description, impact, and a **coded proof of concept** with
   instructions to run it (a Foundry test or a fork script). A PoC is
   **required for T2 and above**; a report without one is held until it has
   one.
2. We acknowledge within **72 hours** and give a **severity decision within
   14 days** of a complete report, keeping you updated through the fix.
3. We pay within **14 days of the fix shipping** (or of the decision, when no
   fix is needed), and publish every payout with its transaction hash.
4. Please give us **up to 90 days** (or until a fix ships, whichever is sooner)
   before any public disclosure. Coordinated disclosure only.

---

## Scope (in)

The **deployed Arbitrum One contracts** recorded in
[`MAINNET_ADDRESSES.md`](./MAINNET_ADDRESSES.md) — and their source in
`contracts/` (also served at [timbswap.xyz/source](https://timbswap.xyz/source/)).
The current audit freeze is commit `3676750`; where a deployed contract differs,
the deployed source is what counts. Chain in scope: **Arbitrum One**. In scope by category:

- **DEX core** — `TimbSwapFactory`, `TimbSwapRouter`, the TIMBS/WETH pair.
- **Prize game** — `TimbPrize`, `GameRegistry`, `PrizeEscrow`, `VRFEntropy`,
  `EligibleTokenRegistry`, and `GasFaucet` (the keep-alive faucet the beta
  deploy adds on Arbitrum One).
- **Token & incentives** — `TIMBSToken`, `TimbStaking`, `TimbFarm`,
  `TimbLockVault`, `TimbYieldVault`, `TimbTreasury`, and `TimbBoostFarm`
  (once deployed and listed in `MAINNET_ADDRESSES.md`).
- **Governance** — `TimbGovernance`, `TimelockController`.
- **Airdrop** *(deployed and listed in `MAINNET_ADDRESSES.md`; paused until it
  is redeployed from the fixed source for the TIMBS launch)* —
  `TimbAirdropDistributor`, a capped distributor for faucet-claim rewards on
  Arbitrum One. It custodies a small pre-funded TIMB float behind
  `totalCap` / `perRoundCap` / a one-way `claimed[round][recipient]` flag.
  In scope: draining or exceeding the float or caps, paying an address twice,
  bypassing the dispatcher/owner gate or the pause.

We're most interested in: **theft or permanent loss/freezing of user or protocol
funds**, breaking the reward-solvency invariant (paying tokens not held), prize
outcome manipulation, escrow/pot drainage, wiring/authorization bypass, and
settlement/liveness griefing.

## Scope (out)

- The **frontend / static site**, `config.js`, and any off-chain keeper or
  telemetry infrastructure — *cosmetic* issues only. A display bug that could
  **mislead a user into a losing on-chain action** is in scope as **T1** below.
  The airdrop's **off-chain half** (the faucet-claim gate, Turnstile, the
  `airdrop_outbox` table, the `airdrop-dispatch` sender) follows the same rule:
  getting an *ineligible* address queued is **T2** at most, because the
  on-chain caps and `claimed[]` flag bound what any queued row can ever be
  worth; only an off-chain fault that produces a **duplicate or over-cap
  on-chain payment** lands in T3–T4 — and that requires a contract bug, which
  is in scope above.
  (During the capped beta client telemetry is **localStorage-only** — no network
  sink, so there is no telemetry pipeline to exploit; if an aggregated sink is re-enabled
  post-audit it will be hardened and brought explicitly into scope.)
- **Unsupported token classes.** The AMM is Uniswap V2-style and, like V2, does
  not support fee-on-transfer, rebasing or ERC-777 hook tokens. A swap, add or
  remove that delivers less of such a token than quoted is by design, not a bug.
- **Testnet** (Arbitrum Sepolia) deployments — no value, not in scope.
- **Third-party** code and infra: Chainlink VRF, OpenZeppelin, the Arbitrum
  sequencer/bridge, RPC providers, wallets.
- **Known issues** listed under [Known issues](#known-issues) below, and
  issues found by the independent audit that are pending a fix.
- Findings that need a **trusted role** to act maliciously or be misconfigured
  (see [Trusted roles and hard limits](#trusted-roles-and-hard-limits)).
- Economic or game-design critiques that show no loss of funds and no broken
  rule.
- Gas-optimization suggestions, best-practice notes without a concrete exploit,
  and automated-scanner output without a working PoC.

### Wallet & frontend interaction

"Wallet connection issues" split on one line — is a user's **money** at risk, or
just their **convenience**?

- **Out** (a normal bug / support request, not the bounty): failure to connect,
  disconnect, wrong-network detection, chain-switch prompts — and any fault in
  the wallet software, the WalletConnect relay, or an RPC provider (third-party).
- **In**: anything that can **misdirect or drain funds** —
  - a **`config.js` contract address pointing to a wrong/unintended contract**,
    so approvals and swaps route to the wrong place → **T3 (misrouting)**;
  - a **transaction or signature that does more than the UI states** — e.g. an
    oversized/unbounded token approval where none is needed → **T1**, scaling up
    by impact;
  - **chain/network confusion** that leads a user to sign on the wrong network
    believing they are on Arbitrum One → **T1**.

Rule of thumb: *connection* problems are out; *interaction* problems that can
cost a user funds are in.

## Trusted roles and hard limits

These roles are **trusted**. A finding that needs one of them to act
maliciously, or to be misconfigured, is out of scope; **taking** one of them
without its key is T5.

- **Owner** of each owned contract: the team's keys through the capped beta,
  the `TimelockController` from the TIMBS launch.
- **Treasury operator:** may withdraw ETH from `TimbTreasury` up to the
  per-window cap the owner sets.
- **Dispatcher and pauser** of `GasFaucet` and `TimbAirdropDistributor`: the
  dispatcher pays claims; the pauser can pause.
- **Game keepers hold no special role.** Settlement (`settleSegment`), re-requesting
  a stalled draw (`rearmSegment`) and ticket activation
  (`activateRoundEntries`) are open to anyone, so a missing keeper delays the
  game but cannot block it.

Whatever the owner sets, the contracts enforce these limits; breaking one is
in scope:

- The router's protocol fee is 0–5 bps (`MAX_PROTOCOL_FEE_BPS`).
- TIMBS supply never exceeds `HARD_CAP` (100M).
- Locks run 24–320 hours (`MIN_DURATION` / `MAX_DURATION`), and
  `TimbLockVault.recoverERC20` can take only the balance above locked totals.
- The boosted farm stops accruing once owed rewards reach 99% of its reserve
  (`SOLVENCY_STOP_BPS`).
- The entrant limit per string can be set to at most 250
  (`MAX_ENTRANTS_PER_STRING`), the refund window to 4–24 rounds, and a
  ticket's extra rounds to at most 12.

## Design choices

- **Randomness.** Each segment's draw comes from Chainlink VRF through
  `VRFEntropy`. Anyone can re-request a stalled draw; the module refuses once a
  draw has landed, so a re-request can never reroll a result.
- **Rounds.** A round is six segments of a 59:45 entry window plus a
  15-second settlement window, about 6 hours in all.
- **Game clock.** At each segment start `TimbPrize` signals the owner-set
  `ActivityClock`. The call is gas-capped and a failure is caught, so a broken
  clock cannot block settlement; while the game is stalled, farm and staking
  rewards stop accruing.
- **Yield vault.** `TimbYieldVault` is a treasury-funded subsidy that adds
  yield to the pot; it holds no user deposits.
- **AMM.** A Uniswap V2-style pair and router (see the unsupported token
  classes above).

## Known issues

Out of scope as reports. An exploit that goes *beyond* the behaviour described
is still in scope.

- Fee-on-transfer, rebasing and ERC-777 tokens are unsupported (standard
  ERC-20 only).
- The owner-gated admin powers (pause, `emergencyWithdraw`,
  `adminMarkIneligible`, parameter setters); see trusted roles above.
- Read-only reentrancy on `Pair.getReserves()` (the standard V2 integrator
  hazard).
- `GameRegistry.submitEntry` refunds an overpayment before writing state; it is
  guarded by `nonReentrant`.
- `TimbPrize` cannot sweep harvest ETH stranded after the game is retired.
- `TIMBSToken.entryCostETH()` is a placeholder.
- The deployed `TimbAirdropDistributor` predates a fix in source; it stays
  paused until it is redeployed for the TIMBS launch.
- Static-analysis output at the audit freeze (Slither 0.11.6, Aderyn 0.6.8) has
  been triaged, and none of it is exploitable as found (summary in
  `dev-docs/AUDIT_PREP.md` §5). A report that repeats a detector hit needs a
  working exploit to count.
- Issues found by the independent audit and pending a fix; they are added here
  as they are confirmed.

## Severity & rewards

Severity is **impact-based**: the tier comes from what the bug does (funds
lost or frozen, and for how long), not from which contract it is in. Rewards
are paid in **USDT on Arbitrum One**, from a single bounty wallet whose live
balance is published on the [Protocol page](https://timbswap.xyz/gov/#bounty) —
you can read it on-chain before deciding whether the program is worth your time.

Each accepted finding is **paid in full on its own**: rewards are not split
between reports, and every tier has a **minimum**, so a valid finding is never
worth withholding. During the capped beta **no single payout exceeds $500** (the
program cap); the bands and the cap rise after the independent audit as the
value-at-risk ceiling is lifted.

| Tier | Impact | Reward (capped beta) |
|---|---|---|
| **T1** UI / display | A display or labelling bug that could **mislead a user into a losing on-chain action** (e.g. wrong pot/price/reward numbers shown). Pure cosmetic issues are out of scope. | **credit + up to $50** |
| **T2** Low | **Recoverable** settlement or liveness DoS lasting **more than one round**, with no funds lost: keeper/automation failures, VRF stall / `rerequest` griefing, gas growth that can block settlement or claims, the observability events firing (`YieldHarvestFailed`, `PotShareForwardFailed`, …) with value stuck or degraded, not lost. | **$50 – $100** (minimum $50) |
| **T3** Medium | Value routed to the wrong place or mis-split: buyback 5/20/75, the lapse split (70/30 by default, 100% to the pot in the beta), pot/escrow/refund accounting. Funds frozen for **more than one round (6 hours) and up to 24 hours**. Off-chain-signaling **governance** manipulation (voting-power/quorum bypass): votes are signaling only and cannot move funds. **Airdrop:** a duplicate payment to one address (`claimed[]` bypass) or a `perRoundCap` breach, bounded by `totalCap`. | **$100 – $250** (minimum $100) |
| **T4** High | TIMBS minted without authority or past the cap, or its per-transaction transfer cap bypassed; a DEX `k`-invariant break or taking other LPs' share; a **reward-solvency** break (paying tokens the contract doesn't hold); a whitelist bypass; user funds frozen for **more than 24 hours** but recoverable; theft or permanent freezing of rewards or yield not yet paid to anyone. **Airdrop:** draining the small, capped distributor float, exceeding `totalCap`, or calling `distribute()` without the dispatcher/owner key or through the pause. | **$250 – $450** (minimum $250) |
| **T5** Critical | **Direct theft, or permanent freezing, of funds the contracts hold**: ticket principal in `GameRegistry`, `PrizeEscrow` (pot and winnings), `TimbYieldVault`, `TimbTreasury`, the pair, staked or locked tokens. **Prize-outcome manipulation** (predicting or biasing the VRF draw). Taking a trusted role without its key. | **10% of the funds directly at risk**, minimum **$450**, maximum the program cap (**$500**) |

How a reward is worked out:

- **Funds at risk** are counted at the time of the report. Where the owner can
  stop an exploit (a pause or another owner action), they are counted over
  **one round (6 hours)** of exploitation: the solvency watchdog checks every
  15 minutes and alerts the owner to pause. A drain in one transaction is
  counted in full.
- **One-block DoS.** A DoS that makes a transaction revert in one block but
  lets it succeed in the next is graded on that one occurrence, even if it can
  be repeated. It counts only when the action is time-sensitive, such as an
  entry or a settlement inside its window.
- **Reentrancy** that bypasses the `nonReentrant` guards is priced by its
  impact — a reentrancy that drains escrow is a T5, not a tier of its own.
- **Within a band**, report quality sets the amount: a clear root cause, a
  proposed fix, or a chain across contracts moves a report to the top of its
  band.

Final severity and reward are at the maintainers' discretion, guided by the
[Immunefi severity classification](https://immunefi.com/immunefi-vulnerability-severity-classification-system-v2-3/)
as a reference. First valid reporter of a unique issue is eligible.

The **testnet phase** (closed 26 October 2026) settled **pari-mutuel**, splitting
each tier's share among its accepted reports. The capped-beta program does not
split rewards.

### Why disclosure beats exploitation (flow vs. stock)

Two independent controls keep the honest payout larger than the exploit payoff,
each covering a different class of bug:

- **Flow bugs** siphon what *moves through* a round — ticket entries, pot
  contributions, lapse splits, buyback throughput. The **6-hour round frame**
  bounds these: realizable value ≈ one round's flow × the few rounds before
  monitoring (the solvency watchdog alerts the owner) and an owner `pause()`
  stop it (see
  the capped-beta guardrails notes; shared with auditors, not published).
  The haul is small, so a T2–T3 bounty dominates. Most of the game-mechanic
  surface is here.
- **Stock bugs** hit *accumulated* value — draining escrow, a vault, the
  treasury, or the LP in a single transaction. The round frame does **nothing**
  for these; there are no rounds to wait out. Here it is the **value-at-risk
  ceiling** that keeps the exploit prize bounded so disclosing still wins.

**The cap and the ceiling move together.** A $500 top bounty only out-competes a
drain while the drainable stock stays roughly at or below it. That makes the
program cap a *discipline on accumulation*: total reachable value (LP + pot +
staked + vault + treasury + the airdrop distributor's float, when that leg is
live) must be held low enough that $500 remains the rational choice over
exploiting. The airdrop float is a *stock* in this sense — it sits in one
contract and a bug takes all of it at once — which is why it is kept small
and topped up in tranches rather than funded to the cap
(the capped-beta guardrails notes, §1; shared with auditors, not published). When accumulation approaches that line, it is a
graduation trigger — raise the cap and the bands, or tighten the on-chain caps
(the capped-beta guardrails notes).

The two levers do different jobs — the round frame bounds *flow*, the VaR cap
bounds *stock* — and together they make "collect the bounty and close the gap"
the rational move across the whole table.

## Rules of engagement

- **Test on local forks or testnet only.** Never exploit, drain, or DoS the live
  mainnet contracts or infrastructure.
- **Never touch other users' funds or data.** No mainnet transactions beyond what
  a minimal, non-destructive PoC needs.
- No social engineering, phishing, physical attacks, or targeting of team members
  or third parties.
- One report per unique root cause; don't spam variants.
- Check automated-scanner output by hand before reporting it; only a working
  PoC counts.

## Safe harbor

For research conducted in **good faith** and within these rules, we will not
pursue or support legal action against you, and we consider your activity
authorized. This is **not** authorization to violate any law or to access
accounts/data that are not yours. If in doubt, ask first via the private channel.

## Eligibility

- Not open to current or former TimbSwap contributors, or their immediate family.
- You must comply with applicable sanctions/AML law; we cannot pay sanctioned
  individuals or jurisdictions. KYC may be required before payout.

---

*This policy covers the capped-beta window. After the independent audit and as
the value-at-risk ceiling rises, scope and reward bands will be revised upward.
The surrounding safety posture is in the capped-beta guardrails notes, which are shared with auditors and not published.*
