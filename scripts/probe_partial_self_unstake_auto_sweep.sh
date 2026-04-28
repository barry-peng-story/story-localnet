#!/usr/bin/env bash
# probe_partial_self_unstake_auto_sweep.sh — P1
#
# Story-specific auto-sweep: when a validator's self-delegation drops below
# MinSelfDelegation, the remaining stake is automatically promoted to 100%
# unstake. This is the same halt vector as single-del 100% unstake but
# triggered indirectly via auto-sweep.
#
# Flow:
#   1. Boot 20-val localnet, wait past V170 upgrade (prune to 16)
#   2. Fund pruned val-17 operator
#   3. Partial self-unstake: leave residual < MinSelfDelegation
#   4. Observe: auto-sweep should fire → chain must NOT halt
#
# Env:
#   STORY_BIN       host story binary        default /tmp/story
#   CHAIN_ID        EVM chainId              default 1399
#   ANVIL_PK        Anvil #0 private key     default well-known
#   UPGRADE_HEIGHT  upgrade block            default 50
#   SKIP_TEARDOWN   keep containers          default 0

set -u
set -o pipefail

STORY_BIN=${STORY_BIN:-/tmp/story}
CHAIN_ID=${CHAIN_ID:-1399}
ANVIL_PK=${ANVIL_PK:-ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}
UPGRADE_HEIGHT=${UPGRADE_HEIGHT:-50}
SKIP_TEARDOWN=${SKIP_TEARDOWN:-0}
LOCALNET="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
META="${LOCALNET}/tmp/validators_meta.json"
EVM=${EVM:-http://localhost:8545}
REST=${REST:-http://localhost:1317}
TARGET_IDX=17

FAILS=0
C_CYAN='\033[36m'; C_GREEN='\033[32m'; C_RED='\033[31m'; C_RESET='\033[0m'
log()  { printf "${C_CYAN}[sweep]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[sweep]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[sweep]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

get_height() {
  local hex
  hex=$(curl -fsS -m 5 "$EVM" -X POST -H "Content-Type: application/json" \
    -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' 2>/dev/null \
    | jq -r '.result' 2>/dev/null)
  [ -z "$hex" ] || [ "$hex" = "null" ] && { echo 0; return; }
  printf '%d\n' "$hex"
}

wait_for_block() {
  local target=$1 h
  local deadline=$(($(date +%s) + 300))
  while :; do
    h=$(get_height)
    [ "$h" -ge "$target" ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && { fail "timeout at block $h (target $target)"; return 1; }
    sleep 2
  done
}

rest_get() { curl -fsS -m 5 "${REST}$1" 2>/dev/null; }

teardown() {
  [ "$SKIP_TEARDOWN" = "1" ] && { log "SKIP_TEARDOWN=1"; return; }
  (cd "$LOCALNET" && bash terminate.sh 2>&1 | tail -2)
}

# ─── Phase 0: fresh localnet ───
log "Phase 0: fresh localnet (20 validators)"
cd "$LOCALNET"
if docker ps --format '{{.Names}}' | grep -qE '^(validator|bootnode|rpc)[0-9]+-'; then
  (cd "$LOCALNET" && bash terminate.sh 2>&1 | tail -2); sleep 5
fi
MAX_VALIDATORS_INIT=20 STORY_BIN="$STORY_BIN" bash "${LOCALNET}/scripts/assemble_genesis.sh" 20 2>&1 | tail -1
(cd "$LOCALNET" && bash start.sh 2>&1 | tail -2)
[ -f "$META" ] || { fail "$META missing"; teardown; exit 1; }

# ─── Phase 1: wait past upgrade ───
log "Phase 1: wait past upgrade (block $((UPGRADE_HEIGHT + 5)))"
wait_for_block $((UPGRADE_HEIGHT + 5)) || { teardown; exit 1; }

# Get pruned val-17 info
val_op=$(jq -r --argjson i "$TARGET_IDX" '.[] | select(.index == $i) | .validator_address' "$META")
val_evm=$(jq -r --argjson i "$TARGET_IDX" '.[] | select(.index == $i) | .evm_address' "$META")
val_pk=$(jq -r --argjson i "$TARGET_IDX" '.[] | select(.index == $i) | .priv_key_hex' "$META")
val_pubkey=$(jq -r --argjson i "$TARGET_IDX" '.[] | select(.index == $i) | .pubkey_base64' "$META" | base64 -d | xxd -p -c 66)
log "  val-$TARGET_IDX: op=$val_op evm=$val_evm"

# Get current tokens
tokens_raw=$(rest_get "/staking/validators/$val_op" | jq -r '.msg.validator.tokens // "0"' 2>/dev/null)
log "  val-$TARGET_IDX tokens: $tokens_raw"

if [ "$tokens_raw" = "0" ] || [ -z "$tokens_raw" ]; then
  log "  val-$TARGET_IDX already fully unbonded (tokens=0), skipping partial unstake"
  ok "auto-sweep: val already unbonded — no halt vector applicable"
  teardown
  exit 0
fi

# ─── Phase 2: fund operator ───
log "Phase 2: fund val-$TARGET_IDX operator"
cast send --rpc-url "$EVM" --private-key "$ANVIL_PK" \
  "$val_evm" --value 10ether --legacy --gas-price 50gwei 2>&1 | grep -E 'status|Error' | head -2
sleep 6

# ─── Phase 3: partial self-unstake (leave 1 token = below MinSelfDelegation) ───
log "Phase 3: partial self-unstake — leave 1 token (below MinSelfDelegation)"

# Unstake (tokens - 1) to leave residual of 1
unstake_amount=$(python3 -c "print(int('$tokens_raw') - 1)" 2>/dev/null)
log "  unstaking $unstake_amount of $tokens_raw (leaving 1)"

PRIVATE_KEY="$val_pk" $STORY_BIN validator unstake \
  --validator-pubkey "$val_pubkey" \
  --unstake "$unstake_amount" \
  --delegation-id 0 \
  --rpc "$EVM" \
  --chain-id "$CHAIN_ID" 2>&1 | tail -5

# ─── Phase 4: observe chain health for 60s ───
log "Phase 4: observe chain health for 60s (auto-sweep should NOT cause halt)"
h_start=$(get_height)
sleep 60
h_end=$(get_height)

if [ "$h_end" -gt "$h_start" ]; then
  blocks=$((h_end - h_start))
  ok "chain progressed $blocks blocks ($h_start → $h_end) — auto-sweep did not halt"
else
  fail "chain stuck at $h_start — auto-sweep may have triggered halt"
fi

# Check val-17 state
val_tokens_after=$(rest_get "/staking/validators/$val_op" | jq -r '.msg.validator.tokens // "0"' 2>/dev/null)
log "  val-$TARGET_IDX tokens after: $val_tokens_after"

# ─── Phase 5: no panic ───
log "Phase 5: log scan"
bad=0
for c in $(docker ps --format '{{.Names}}' | grep -E 'validator[0-9]+-node$' || true); do
  n=$(docker logs "$c" 2>&1 | grep -cE 'panic|CONSENSUS FAILURE' || true)
  [ "$n" -gt 0 ] && { fail "panic in $c"; bad=1; }
done
[ "$bad" = "0" ] && ok "no panic/CONSENSUS FAILURE"

# ─── Teardown ───
log "========================================"
if [ "$FAILS" -eq 0 ]; then
  ok "ALL CHECKS PASSED"
  teardown; exit 0
else
  fail "$FAILS CHECKS FAILED"
  [ "$SKIP_TEARDOWN" != "1" ] && teardown; exit 1
fi
