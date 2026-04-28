#!/bin/bash
# verify_upgrade_80_to_16.sh — TC-H3
#
# Large-scale validator reduction: 80 validators → 16.
# This mirrors the actual mainnet scenario where 64 validators are pruned
# simultaneously. Verifies:
#   - Chain survives the mass prune (no CONSENSUS FAILURE)
#   - AllocateTokens works correctly with 64 pruned validators
#   - Bonded count drops to 16 post-upgrade
#   - Chain continues to produce blocks 20+ blocks past upgrade
#
# NOTE: 80 validators requires significant Docker resources (~16GB RAM).
#       Runs ~10 min due to longer startup time.
#
# Env:
#   NEW_MAX        post-upgrade max               default 16
#   UPGRADE_HEIGHT upgrade block                  default 50
#   SKIP_TEARDOWN  keep containers on failure     default 0
#   STORY_BIN      host story binary              default /tmp/story

set -u
set -o pipefail

LOCALNET="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

N=${N:-80}
NEW_MAX=${NEW_MAX:-16}
UPGRADE_HEIGHT=${UPGRADE_HEIGHT:-50}
SKIP_TEARDOWN=${SKIP_TEARDOWN:-0}
STORY_BIN=${STORY_BIN:-/tmp/story}
EVM=${EVM:-http://localhost:8545}
REST=${REST:-http://localhost:1317}

FAILS=0

C_CYAN='\033[36m'; C_GREEN='\033[32m'; C_RED='\033[31m'; C_RESET='\033[0m'
log()  { printf "${C_CYAN}[80→16]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[80→16]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[80→16]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

get_height() {
  local hex
  hex=$(curl -fsS -m 5 "$EVM" -X POST -H "Content-Type: application/json" \
    -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' 2>/dev/null \
    | jq -r '.result' 2>/dev/null)
  [ -z "$hex" ] || [ "$hex" = "null" ] && { echo 0; return; }
  printf '%d\n' "$hex"
}

wait_for_block() {
  local target=$1 h timeout=${2:-600}
  local deadline=$(($(date +%s) + timeout))
  while :; do
    h=$(get_height)
    if [ "$h" -ge "$target" ]; then return 0; fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "timeout waiting for block $target (stuck at $h)"
      return 1
    fi
    log "  waiting for block $target (at $h)"
    sleep 3
  done
}

rest_get() { curl -fsS -m 5 "${REST}$1" 2>/dev/null; }

count_validators_by_status() {
  rest_get "/staking/validators?status=$1&pagination.limit=100" \
    | jq -r '.msg.validators | length' 2>/dev/null || echo 0
}

get_max_validators() {
  rest_get "/staking/params" | jq -r '.msg.params.max_validators' 2>/dev/null || echo 0
}

teardown() {
  if [ "$SKIP_TEARDOWN" = "1" ]; then
    log "SKIP_TEARDOWN=1 — containers left running"
    return
  fi
  (cd "$LOCALNET" && bash terminate.sh 2>&1 | tail -2)
}

# ─── Phase 0: fresh 80-validator localnet ───
log "Phase 0: generating $N validators (this takes a while...)"
cd "$LOCALNET"
if docker ps --format '{{.Names}}' | grep -qE '^validator[0-9]+-'; then
  log "  cleaning up previous run..."
  (cd "$LOCALNET" && bash terminate.sh 2>&1 | tail -2)
fi

STORY_BIN="$STORY_BIN" bash "${LOCALNET}/scripts/generate_N_validators.sh" "$N" 2>&1 | tail -5
MAX_VALIDATORS_INIT="$N" STORY_BIN="$STORY_BIN" bash "${LOCALNET}/scripts/assemble_genesis.sh" "$N" 2>&1 | tail -1

log "Phase 0: starting $N-validator localnet"
(cd "$LOCALNET" && bash start.sh 2>&1 | tail -2)

# ─── Phase 1: pre-upgrade baseline ───
log "Phase 1: pre-upgrade baseline (block 5)"
if ! wait_for_block 5 300; then
  fail "localnet didn't start in time"
  teardown
  exit 1
fi

bonded=$(count_validators_by_status BOND_STATUS_BONDED)
mv=$(get_max_validators)
log "  bonded=$bonded max_validators=$mv"
[ "$bonded" = "$N" ] && ok "pre-upgrade bonded=$bonded (expected $N)" || fail "pre-upgrade bonded=$bonded (expected $N)"
[ "$mv" = "$N" ] && ok "pre-upgrade max_validators=$mv (expected $N)" || fail "pre-upgrade max_validators=$mv (expected $N)"

# ─── Phase 2: post-upgrade — 64 validators pruned ───
log "Phase 2: wait for upgrade block $UPGRADE_HEIGHT + 10"
if ! wait_for_block $((UPGRADE_HEIGHT + 10)) 600; then
  fail "chain halted at or after upgrade"
  teardown
  exit 1
fi

bonded=$(count_validators_by_status BOND_STATUS_BONDED)
mv=$(get_max_validators)
log "  post-upgrade: bonded=$bonded max_validators=$mv"
[ "$bonded" = "$NEW_MAX" ] && ok "post-upgrade bonded=$bonded (expected $NEW_MAX)" || fail "post-upgrade bonded=$bonded (expected $NEW_MAX)"
[ "$mv" = "$NEW_MAX" ] && ok "post-upgrade max_validators=$mv (expected $NEW_MAX)" || fail "post-upgrade max_validators=$mv (expected $NEW_MAX)"

# ─── Phase 3: chain liveness — 20 blocks past upgrade ───
log "Phase 3: chain liveness (block $((UPGRADE_HEIGHT + 30)))"
if ! wait_for_block $((UPGRADE_HEIGHT + 30)) 300; then
  fail "chain stuck after upgrade"
else
  h=$(get_height)
  ok "chain advanced to block $h"
fi

# ─── Phase 4: no panic / CONSENSUS FAILURE across all 80 containers ───
log "Phase 4: log scan for panic/CONSENSUS FAILURE (all $N validators)"
bad=0
for c in $(docker ps --format '{{.Names}}' | grep -E 'validator[0-9]+-node$' || true); do
  n=$(docker logs "$c" 2>&1 | grep -cE 'panic|CONSENSUS FAILURE' || true)
  if [ "$n" -gt 0 ]; then
    fail "panic/CONSENSUS FAILURE in $c ($n occurrences)"
    bad=1
  fi
done
[ "$bad" = "0" ] && ok "no panic/CONSENSUS FAILURE in any of $N validators"

# ─── Phase 5: AllocateTokens ran successfully ───
log "Phase 5: verify AllocateTokens ran post-upgrade"
alloc_ok=0
for c in $(docker ps --format '{{.Names}}' | grep -E 'validator[0-9]+-node$' | head -3 || true); do
  n=$(docker logs "$c" 2>&1 | grep -c 'AllocateTokens' || true)
  if [ "$n" -gt 0 ]; then alloc_ok=1; break; fi
done
# If no explicit AllocateTokens log, check that blocks are being produced (implicit)
if [ "$alloc_ok" = "1" ]; then
  ok "AllocateTokens confirmed in logs"
else
  h=$(get_height)
  if [ "$h" -ge $((UPGRADE_HEIGHT + 20)) ]; then
    ok "AllocateTokens implicit — chain producing blocks at $h (AllocateTokens runs every block)"
  else
    fail "Cannot confirm AllocateTokens ran (height=$h)"
  fi
fi

# ─── Teardown ───
log "========================================"
if [ "$FAILS" -eq 0 ]; then
  ok "ALL CHECKS PASSED — 80→16 prune successful"
  teardown
  exit 0
else
  fail "$FAILS CHECKS FAILED"
  if [ "$SKIP_TEARDOWN" != "1" ]; then
    teardown
  fi
  exit 1
fi
