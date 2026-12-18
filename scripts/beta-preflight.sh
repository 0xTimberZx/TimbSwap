#!/bin/sh
# beta-preflight.sh — read-only chain checks before running DeployBeta on
# Arbitrum One (dev-docs/BETA_ETH_ONLY.md §10, step 2).
#
# Every read is a `cast call`; nothing is signed or sent. DeployBeta deploys
# every player-facing contract fresh, so the script checks what DeployBeta's
# PRE-FLIGHT block requires (the Phase-2 game never started; the ETH its escrow
# and vault leave behind is acknowledged), plus the things the script cannot see
# until it broadcasts: that the deployer owns the Phase-1 router it pauses, that
# the VRF values in .env.beta match the live entropy, and that the
# lapsed-principal sink was copied and not guessed.
#
# Usage (never commit .env.beta; load the key with `read -s`):
#   source .env.beta
#   R1=https://arb1.arbitrum.io/rpc sh scripts/beta-preflight.sh
#
# Exit 0 only when every expectation holds. Lines marked "info" are printed for
# the operator and never fail the run.
set -u
: "${R1:?set R1 to an Arbitrum One RPC URL}"
CAST=${CAST:-cast}
OLD_ENTROPY=${OLD_ENTROPY_ADDR:-0x862aa09cbdeb0d7b003b66773304c996ede7c4b9}
ZERO=0x0000000000000000000000000000000000000000

fail=0
lc() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }
# cast appends " [1e18]" style annotations to large integers; drop them.
call() { "$CAST" call "$1" "$2" --rpc-url "$R1" 2>/dev/null | sed 's/ \[.*$//'; }
ok()   { printf '  ok    %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=1; }
info() { printf '  info  %s\n' "$1"; }
expect_eq() { # label got want
  if [ "$(lc "$2")" = "$(lc "$3")" ]; then ok "$1 = $2"; else bad "$1 = $2 (expected $3)"; fi
}
need() { # ENV_NAME
  eval "v=\${$1:-}"
  if [ -z "$v" ]; then bad "$1 is not set in the environment"; fi
}
has_code() { # label addr
  code=$("$CAST" code "$2" --rpc-url "$R1" 2>/dev/null)
  if [ -n "$code" ] && [ "$code" != "0x" ]; then ok "$1 has code at $2"; else bad "$1 has no code at $2"; fi
}

echo "== environment"
for n in DEPLOYER_PRIVATE_KEY TIMBS_TOKEN_ADDR PROTOCOL_SINK_ADDR ROUTER_ADDR \
         STAKING_ADDR WETH_ADDR USDC_ADDR WBTC_ADDR ARB_ADDR LINK_ADDR \
         FAUCET_DISPATCHER VRF_COORDINATOR VRF_KEY_HASH VRF_SUB_ID VRF_EXTRA_ARGS \
         EXPECT_OLD_PRIZE EXPECT_OLD_REGISTRY OLD_PRIZE_ESCROW_ADDR OLD_YIELD_VAULT_ADDR; do need "$n"; done
[ "$fail" = 1 ] && { echo "fix the environment first (env.beta.example)"; exit 1; }

echo "== chain"
chain=$("$CAST" chain-id --rpc-url "$R1" 2>/dev/null)
expect_eq "chain id" "$chain" 42161
deployer=$("$CAST" wallet address --private-key "$DEPLOYER_PRIVATE_KEY" 2>/dev/null)
[ -n "$deployer" ] || { bad "could not derive the deployer address from DEPLOYER_PRIVATE_KEY"; exit 1; }
info "deployer $deployer balance $("$CAST" balance "$deployer" --rpc-url "$R1" -e 2>/dev/null) ETH"

echo "== live contracts the script reads have code"
has_code TIMBSToken             "$TIMBS_TOKEN_ADDR"
has_code "Phase-1 router"       "$ROUTER_ADDR"
has_code TimbStaking            "$STAKING_ADDR"
has_code WETH                   "$WETH_ADDR"
has_code USDC                   "$USDC_ADDR"
has_code WBTC                   "$WBTC_ADDR"
has_code ARB                    "$ARB_ADDR"
has_code LINK                   "$LINK_ADDR"
has_code "old prize"            "$EXPECT_OLD_PRIZE"
has_code "old registry"         "$EXPECT_OLD_REGISTRY"
has_code "old entropy"          "$OLD_ENTROPY"

echo "== PRE-FLIGHT (what DeployBeta will require)"
expect_eq "oldPrize.gameStarted" "$(call "$EXPECT_OLD_PRIZE"  'gameStarted()(bool)')"     false
expect_eq "oldRegistry.timbPrize" "$(call "$EXPECT_OLD_REGISTRY" 'timbPrize()(address)')" "$EXPECT_OLD_PRIZE"
eb=$("$CAST" balance "$OLD_PRIZE_ESCROW_ADDR" --rpc-url "$R1" 2>/dev/null)
vb=$("$CAST" balance "$OLD_YIELD_VAULT_ADDR" --rpc-url "$R1" 2>/dev/null)
info "old escrow balance $eb wei, old vault balance $vb wei (left behind; the new game does not use them)"
left=$(echo "${eb:-0} + ${vb:-0}" | bc 2>/dev/null)
expect_eq "ACK_LEFT_BEHIND_WEI (old escrow + vault)" "${ACK_LEFT_BEHIND_WEI:-0}" "${left:-unknown}"

echo "== ownership (the only onlyOwner calls DeployBeta makes on live contracts)"
expect_eq "Phase-1 router.owner" "$(call "$ROUTER_ADDR" 'owner()(address)')" "$deployer"
expect_eq "Phase-1 router.paused (before the run)" "$(call "$ROUTER_ADDR" 'paused()(bool)')" false
info "Phase-1 factory $(call "$ROUTER_ADDR" 'factory()(address)') is left as it is; its pairs stay withdrawable"
if [ -n "${AIRDROP_ADDR:-}" ] && [ "$(lc "$AIRDROP_ADDR")" != "$ZERO" ]; then
  has_code TimbAirdropDistributor "$AIRDROP_ADDR"
  ap=$(call "$AIRDROP_ADDR" 'paused()(bool)')
  ao=$(call "$AIRDROP_ADDR" 'owner()(address)')
  ag=$(call "$AIRDROP_ADDR" 'guardian()(address)')
  info "airdrop paused=$ap owner=$ao guardian=$ag"
  if [ "$ap" = true ]; then ok "airdrop already paused; DeployBeta skips setPaused"
  elif [ "$(lc "$ao")" = "$(lc "$deployer")" ] || [ "$(lc "$ag")" = "$(lc "$deployer")" ]; then ok "deployer may pause the airdrop"
  else bad "airdrop is live and the deployer is neither its owner nor its guardian"; fi
fi

echo "== lapsed-principal sink"
expect_eq "oldRegistry.protocolSink" "$(call "$EXPECT_OLD_REGISTRY" 'protocolSink()(address)')" "$PROTOCOL_SINK_ADDR"

echo "== VRF (copied from the live entropy $OLD_ENTROPY)"
expect_eq "coordinator" "$(call "$OLD_ENTROPY" 'coordinator()(address)')" "$VRF_COORDINATOR"
expect_eq "keyHash"     "$(call "$OLD_ENTROPY" 'keyHash()(bytes32)')"     "$VRF_KEY_HASH"
expect_eq "subId"       "$(call "$OLD_ENTROPY" 'subId()(uint256)')"       "$VRF_SUB_ID"
# VRF is billed in LINK (owner, 18 Dec): VRF_EXTRA_ARGS must be the v2.5
# ExtraArgsV1 blob with nativePayment = false, i.e. bytes4(keccak256(
# "VRF ExtraArgsV1")) followed by abi.encode(false). Check it against
# Chainlink's VRFV2PlusClient. The old entropy's blob may be the native one, so a
# difference from it is reported, not failed.
VRF_LINK_ARGS=0x92fd13380000000000000000000000000000000000000000000000000000000000000000
expect_eq "VRF_EXTRA_ARGS bills in LINK (nativePayment = false)" "$VRF_EXTRA_ARGS" "$VRF_LINK_ARGS"
old_args=$(call "$OLD_ENTROPY" 'extraArgs()(bytes)')
if [ "$(lc "$old_args")" = "$(lc "$VRF_EXTRA_ARGS")" ]; then ok "extraArgs = old entropy's"
else info "old entropy's extraArgs $old_args differ (it may bill natively); the new entropy bills in LINK"; fi
expect_eq "old entropy serves the old prize" "$(call "$OLD_ENTROPY" 'board()(address)')" "$EXPECT_OLD_PRIZE"

echo "== keeper keys"
if [ "$(lc "$FAUCET_DISPATCHER")" = "$(lc "$deployer")" ]; then bad "FAUCET_DISPATCHER is the deployer; use a fresh hot key"; else ok "FAUCET_DISPATCHER is not the deployer"; fi
info "FAUCET_DISPATCHER $FAUCET_DISPATCHER balance $("$CAST" balance "$FAUCET_DISPATCHER" --rpc-url "$R1" -e 2>/dev/null) ETH (gas only)"
if [ -n "${SETTLER_ADDR:-}" ] && [ "$(lc "$SETTLER_ADDR")" != "$ZERO" ]; then
  info "SETTLER_ADDR $SETTLER_ADDR balance $("$CAST" balance "$SETTLER_ADDR" --rpc-url "$R1" -e 2>/dev/null) ETH"
fi

echo
if [ "$fail" = 1 ]; then
  echo "PRE-FLIGHT FAILED: fix the lines marked FAIL before simulating."
  exit 1
fi
cat <<MSG
PRE-FLIGHT OK. Simulate (no broadcast) and read the script's own PRE-FLIGHT block:

  forge script scripts/DeployBeta.s.sol --rpc-url \$R1 -vvvv

Then broadcast, and fill config.mainnet.js from the receipt:

  forge script scripts/DeployBeta.s.sol --rpc-url \$R1 --broadcast --gas-estimate-multiplier 300
  node scripts/fill-beta-config.js --write
MSG
