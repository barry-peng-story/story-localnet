#!/bin/bash
# verify_upgrade_multi_unstake.sh — TC-M3
#
# Multiple pruned validators simultaneously do 100% self-unstake.
# Verifies the chain handles concurrent RemoveValidator calls without halt.
#
# Env:
#   N              pre-upgrade validator count    default 20
#   NEW_MAX        post-upgrade max               default 16
#   UPGRADE_HEIGHT upgrade block                  default 50
#   SKIP_TEARDOWN  keep containers on failure     default 0
#   STORY_BIN      host story binary              default /tmp/story

set -u
set -o pipefail

LOCALNET="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
META="${LOCALNET}/tmp/validators_meta.json"

N=${N:-20}
NEW_MAX=${NEW_MAX:-16}
UPGRADE_HEIGHT=${UPGRADE_HEIGHT:-50}
SKIP_TEARDOWN=${SKIP_TEARDOWN:-0}
STORY_BIN=${STORY_BIN:-/tmp/story}
EVM=${EVM:-http://localhost:8545}
REST=${REST:-http://localhost:1317}
CHAIN_ID=${CHAIN_ID:-1399}
ANVIL_PK=${ANVIL_PK:-ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}

FAILS=0

C_CYAN='\033[36m'; C_GREEN='\033[32m'; C_RED='\033[31m'; C_RESET='\033[0m'
log()  { printf "${C_CYAN}[multi]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[multi]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[multi]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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
    [ "$(date +%s)" -ge "$deadline" ] && { fail "timeout at block $h"; return 1; }
    sleep 2
  done
}

rest_get() { curl -fsS -m 5 "${REST}$1" 2>/dev/null; }

teardown() {
  if [ "$SKIP_TEARDOWN" = "1" ]; then
    log "SKIP_TEARDOWN=1 — containers left running"
    return
  fi
  (cd "$LOCALNET" && bash terminate.sh 2>&1 | tail -2)
}

# ─── Phase 0: fresh localnet ───
log "Phase 0: fresh localnet ($N validators)"
cd "$LOCALNET"
if docker ps --format '{{.Names}}' | grep -qE '^validator[0-9]+-'; then
  (cd "$LOCALNET" && bash terminate.sh 2>&1 | tail -2)
fi
MAX_VALIDATORS_INIT="$N" STORY_BIN="$STORY_BIN" bash "${LOCALNET}/scripts/assemble_genesis.sh" "$N" 2>&1 | tail -1
(cd "$LOCALNET" && bash start.sh 2>&1 | tail -2)

[ -f "$META" ] || { fail "$META missing"; teardown; exit 1; }

# ─── Phase 1: wait past upgrade ───
log "Phase 1: wait past upgrade (block $((UPGRADE_HEIGHT + 5)))"
wait_for_block $((UPGRADE_HEIGHT + 5)) || { teardown; exit 1; }

# ─── Phase 2: fund all pruned validators ───
log "Phase 2: fund all pruned validators (val $((NEW_MAX+1)) to $N)"
PRUNED_COUNT=$((N - NEW_MAX))

for K in $(seq $((NEW_MAX + 1)) "$N"); do
  evm_addr=$(jq -r --argjson idx "$K" '.[] | select(.index == $idx) | .evm_address' "$META")
  log "  funding val-$K ($evm_addr) with 10 IP..."

  # Send 10 IP from Anvil account
  cast send --rpc-url "$EVM" --private-key "$ANVIL_PK" \
    "$evm_addr" --value 10ether --chain-id "$CHAIN_ID" 2>/dev/null || true
done

sleep 5

# ─── Phase 3: submit simultaneous unstake transactions ───
log "Phase 3: submit $PRUNED_COUNT simultaneous 100% self-unstake"

for K in $(seq $((NEW_MAX + 1)) "$N"); do
  op_addr=$(jq -r --argjson idx "$K" '.[] | select(.index == $idx) | .operator_address' "$META")
  priv_key=$(jq -r --argjson idx "$K" '.[] | select(.index == $idx) | .evm_private_key' "$META")
  tokens=$(rest_get "/staking/validators/$op_addr" \
    | jq -r '.msg.validator.tokens // "0"' 2>/dev/null)

  if [ "$tokens" = "0" ] || [ -z "$tokens" ]; then
    log "  val-$K: tokens=0, skipping"
    continue
  fi

  log "  val-$K: unstaking $tokens tokens..."

  # Fire-and-forget: submit unstake tx (don't wait for receipt)
  $STORY_BIN validator unstake \
    --private-key "$priv_key" \
    --unstake "$tokens" \
    --rpc "$EVM" 2>/dev/null &
done

# Wait for all background unstake txs to complete
wait
log "  all unstake transactions submitted"

# ─── Phase 4: observe chain health for 60s ───
log "Phase 4: observe chain health for 60s"
h_start=$(get_height)
sleep 60
h_end=$(get_height)
delta=$((h_end - h_start))

if [ "$delta" -gt 5 ]; then
  ok "TC-M3: chain progressed $delta blocks after $PRUNED_COUNT concurrent unstakes"
else
  fail "TC-M3: chain only progressed $delta blocks (may be stuck)"
fi

# ─── Phase 5: no panic ───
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
  teardown
  exit 0
else
  fail "$FAILS CHECKS FAILED"
  [ "$SKIP_TEARDOWN" != "1" ] && teardown
  exit 1
fi
