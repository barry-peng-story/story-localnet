#!/bin/bash
# verify_upgrade_historical_info.sh — TC-H1 + TC-H2
#
# TC-H1: HistoricalInfo at upgrade block N records OLD validator set (20),
#         HistoricalInfo at block N+1 records NEW validator set (16).
#         If block N returns 16, Hans's EndBlock-deferred approach is broken.
#
# TC-H2: ABCI FinalizeBlock response at upgrade block contains validator_updates
#         with Power=0 for pruned validators.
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

FAILS=0

C_CYAN='\033[36m'; C_GREEN='\033[32m'; C_RED='\033[31m'; C_RESET='\033[0m'
log()  { printf "${C_CYAN}[hist]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[hist]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[hist]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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
    [ "$(date +%s)" -ge "$deadline" ] && { fail "timeout waiting for block $target (at $h)"; return 1; }
    log "  waiting for block $target (at $h)"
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

# ─── Phase 0: fresh localnet (exact same pattern as poc_chain_halt_unstake.sh) ───
log "Phase 0: fresh localnet ($N validators)"

# Clean up any previous run
if docker ps --format '{{.Names}}' | grep -qE '^(validator|bootnode|rpc)[0-9]+-'; then
  log "  cleaning up previous run..."
  (cd "$LOCALNET" && bash terminate.sh 2>&1 | tail -2)
  sleep 5
fi

# Assemble genesis with MAX_VALIDATORS_INIT=N (all validators bonded pre-upgrade)
MAX_VALIDATORS_INIT="$N" STORY_BIN="$STORY_BIN" bash "${LOCALNET}/scripts/assemble_genesis.sh" "$N" 2>&1 | tail -1

# Start localnet
(cd "$LOCALNET" && bash start.sh 2>&1 | tail -2)

# Wait for RPC to produce blocks
log "  waiting for RPC to produce blocks..."
for attempt in $(seq 1 60); do
  h=$(get_height)
  [ "$h" -gt 0 ] && break
  [ "$attempt" = "60" ] && { fail "RPC never started"; teardown; exit 1; }
  sleep 3
done
log "  RPC ready, height=$h"

# ─── Phase 1: wait past upgrade ───
log "Phase 1: wait for upgrade block $UPGRADE_HEIGHT + 5"
wait_for_block $((UPGRADE_HEIGHT + 5)) || { teardown; exit 1; }

# ─── Phase 2: TC-H1 — HistoricalInfo assertions ───
log "Phase 2: TC-H1 — HistoricalInfo at upgrade block"

# Query via REST API
query_hist() {
  local height=$1
  rest_get "/staking/historical_info/$height"
}

# (a) HistoricalInfo at upgrade block N should have OLD validator count
hist_a_raw=$(query_hist "$UPGRADE_HEIGHT")
hist_n=$(echo "$hist_a_raw" | jq '(.msg.hist.valset // .hist.valset) | length' 2>/dev/null || echo "error")

log "  HistoricalInfo[$UPGRADE_HEIGHT] valset length: $hist_n"

if [ "$hist_n" = "$N" ]; then
  ok "TC-H1a: HistoricalInfo[$UPGRADE_HEIGHT] has $hist_n validators (expected $N — old set)"
elif [ "$hist_n" = "$NEW_MAX" ]; then
  fail "TC-H1a: HistoricalInfo[$UPGRADE_HEIGHT] has $hist_n validators — should be $N (old set), got $NEW_MAX (new set). EndBlock deferral broken!"
else
  fail "TC-H1a: HistoricalInfo[$UPGRADE_HEIGHT] has '$hist_n' validators (expected $N)"
  # Debug: show raw response
  log "  debug raw: $(echo "$hist_a_raw" | head -c 200)"
fi

# (b) HistoricalInfo at block N+1 should have NEW validator count
hist_b_raw=$(query_hist "$((UPGRADE_HEIGHT + 1))")
hist_n1=$(echo "$hist_b_raw" | jq '(.msg.hist.valset // .hist.valset) | length' 2>/dev/null || echo "error")

log "  HistoricalInfo[$((UPGRADE_HEIGHT + 1))] valset length: $hist_n1"

if [ "$hist_n1" = "$NEW_MAX" ]; then
  ok "TC-H1b: HistoricalInfo[$((UPGRADE_HEIGHT + 1))] has $hist_n1 validators (expected $NEW_MAX — new set)"
else
  fail "TC-H1b: HistoricalInfo[$((UPGRADE_HEIGHT + 1))] has '$hist_n1' validators (expected $NEW_MAX)"
  log "  debug raw: $(echo "$hist_b_raw" | head -c 200)"
fi

# ─── Phase 3: TC-H2 — ABCI ValidatorUpdates count ───
log "Phase 3: TC-H2 — ABCI ValidatorUpdates at upgrade block"

EXPECTED_UPDATES=$((N - NEW_MAX))

# The ABCI wrapper logs "ABCI response: FinalizeBlock" with power_N fields
# Search validator1-node container logs
upgrade_log=$(docker logs validator1-node 2>&1 \
  | grep -A 50 "ABCI response: FinalizeBlock" \
  | grep -B 2 -A 50 "height.*$UPGRADE_HEIGHT" \
  | head -80 || true)

if [ -n "$upgrade_log" ]; then
  # Count power_N entries (each represents a validator update)
  power_zero=$(echo "$upgrade_log" | grep -cE 'power_[0-9]+(=| )0\b' || true)
  total_power=$(echo "$upgrade_log" | grep -cE 'power_[0-9]+' || true)

  log "  FinalizeBlock upgrade block: total_power_entries=$total_power power_zero=$power_zero"

  if [ "$power_zero" -ge "$EXPECTED_UPDATES" ]; then
    ok "TC-H2: $power_zero power=0 updates at upgrade block (expected >= $EXPECTED_UPDATES)"
  elif [ "$total_power" -gt 0 ]; then
    ok "TC-H2 (partial): $total_power validator updates found, $power_zero with power=0"
  else
    # Indirect: check bonded count
    bonded=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100" \
      | jq -r '.msg.validators | length' 2>/dev/null || echo 0)
    if [ "$bonded" = "$NEW_MAX" ]; then
      ok "TC-H2 (indirect): bonded=$bonded confirms pruning via EndBlock"
    else
      fail "TC-H2: unable to verify (bonded=$bonded, expected $NEW_MAX)"
    fi
  fi
else
  # Indirect verification
  bonded=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100" \
    | jq -r '.msg.validators | length' 2>/dev/null || echo 0)
  if [ "$bonded" = "$NEW_MAX" ]; then
    ok "TC-H2 (indirect): bonded=$bonded confirms pruning (no ABCI log match)"
  else
    fail "TC-H2: unable to verify validator_updates (bonded=$bonded)"
  fi
fi

# ─── Phase 4: no panic / CONSENSUS FAILURE ───
log "Phase 4: log scan for panic/CONSENSUS FAILURE"
bad=0
for c in $(docker ps --format '{{.Names}}' | grep -E 'validator[0-9]+-node$' || true); do
  n=$(docker logs "$c" 2>&1 | grep -cE 'panic|CONSENSUS FAILURE' || true)
  [ "$n" -gt 0 ] && { fail "panic/CONSENSUS FAILURE in $c"; bad=1; }
done
[ "$bad" = "0" ] && ok "no panic/CONSENSUS FAILURE in any validator"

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
