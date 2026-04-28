#!/bin/bash
# verify_upgrade_evm_ops.sh
#
# Verifies that EVM transactions (transfers) work correctly before
# and after the V170 upgrade block. Engine API must handle validator
# set changes without disrupting EVM layer.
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

N=${N:-20}
NEW_MAX=${NEW_MAX:-16}
UPGRADE_HEIGHT=${UPGRADE_HEIGHT:-50}
SKIP_TEARDOWN=${SKIP_TEARDOWN:-0}
STORY_BIN=${STORY_BIN:-/tmp/story}
EVM=${EVM:-http://localhost:8545}
REST=${REST:-http://localhost:1317}
CHAIN_ID=${CHAIN_ID:-1399}
ANVIL_PK=${ANVIL_PK:-ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}

# Random recipient address for transfers
RECIPIENT="0x000000000000000000000000000000000000dEaD"

FAILS=0

C_CYAN='\033[36m'; C_GREEN='\033[32m'; C_RED='\033[31m'; C_RESET='\033[0m'
log()  { printf "${C_CYAN}[evm]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[evm]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[evm]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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

get_evm_balance() {
  local addr=$1 hex
  hex=$(curl -fsS -m 5 "$EVM" -X POST -H "Content-Type: application/json" \
    -d "{\"jsonrpc\":\"2.0\",\"method\":\"eth_getBalance\",\"params\":[\"$addr\",\"latest\"],\"id\":1}" 2>/dev/null \
    | jq -r '.result' 2>/dev/null)
  [ -z "$hex" ] || [ "$hex" = "null" ] && { echo 0; return; }
  python3 -c "print(int('$hex', 16))" 2>/dev/null || echo 0
}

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
if docker ps --format '{{.Names}}' | grep -qE '^(validator|bootnode|rpc)[0-9]+-'; then
  (cd "$LOCALNET" && bash terminate.sh 2>&1 | tail -2)
  sleep 5
fi
MAX_VALIDATORS_INIT="$N" STORY_BIN="$STORY_BIN" bash "${LOCALNET}/scripts/assemble_genesis.sh" "$N" 2>&1 | tail -1
(cd "$LOCALNET" && bash start.sh 2>&1 | tail -2)

# ─── Phase 1: pre-upgrade EVM transfer ───
log "Phase 1: pre-upgrade EVM transfer (block $((UPGRADE_HEIGHT - 10)))"
wait_for_block $((UPGRADE_HEIGHT - 10)) || { teardown; exit 1; }

bal_before_pre=$(get_evm_balance "$RECIPIENT")
log "  recipient balance before pre-upgrade tx: $bal_before_pre"

# Send 0.1 IP
log "  sending 0.1 IP pre-upgrade..."
cast_out_pre=$(cast send --rpc-url "$EVM" --private-key "$ANVIL_PK" \
  "$RECIPIENT" --value 0.1ether --legacy --gas-price 50gwei 2>&1)
cast_rc_pre=$?
log "  cast exit code: $cast_rc_pre"

if [ "$cast_rc_pre" -eq 0 ]; then
  ok "pre-upgrade EVM tx succeeded"
else
  fail "pre-upgrade EVM tx failed (rc=$cast_rc_pre)"
  log "  cast output: $(echo "$cast_out_pre" | tail -3)"
fi
sleep 5

bal_after_pre=$(get_evm_balance "$RECIPIENT")
log "  recipient balance after pre-upgrade tx: $bal_after_pre"

if python3 -c "exit(0 if int('$bal_after_pre') > int('$bal_before_pre') else 1)" 2>/dev/null; then
  ok "pre-upgrade transfer: balance increased"
else
  fail "pre-upgrade transfer: balance did not increase"
fi

# ─── Phase 2: post-upgrade EVM transfer ───
log "Phase 2: post-upgrade EVM transfer (block $((UPGRADE_HEIGHT + 5)))"
wait_for_block $((UPGRADE_HEIGHT + 5)) || { teardown; exit 1; }

bal_before_post=$(get_evm_balance "$RECIPIENT")
log "  recipient balance before post-upgrade tx: $bal_before_post"

# Send 0.2 IP
log "  sending 0.2 IP post-upgrade..."
cast_out_post=$(cast send --rpc-url "$EVM" --private-key "$ANVIL_PK" \
  "$RECIPIENT" --value 0.2ether --legacy --gas-price 50gwei 2>&1)
cast_rc_post=$?
log "  cast exit code: $cast_rc_post"

if [ "$cast_rc_post" -eq 0 ]; then
  ok "post-upgrade EVM tx succeeded"
else
  fail "post-upgrade EVM tx failed (rc=$cast_rc_post)"
  log "  cast output: $(echo "$cast_out_post" | tail -3)"
fi
sleep 5

bal_after_post=$(get_evm_balance "$RECIPIENT")
log "  recipient balance after post-upgrade tx: $bal_after_post"

if python3 -c "exit(0 if int('$bal_after_post') > int('$bal_before_post') else 1)" 2>/dev/null; then
  ok "post-upgrade transfer: balance increased"
else
  fail "post-upgrade transfer: balance did not increase"
fi

# ─── Phase 3: chain liveness ───
log "Phase 3: chain liveness"
h_before=$(get_height)
sleep 10
h_after=$(get_height)
if [ "$h_after" -gt "$h_before" ]; then
  ok "chain progressed $h_before → $h_after"
else
  fail "chain stuck at $h_before"
fi

# ─── Phase 4: no panic ───
log "Phase 4: log scan"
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
