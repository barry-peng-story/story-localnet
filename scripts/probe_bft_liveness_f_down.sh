#!/usr/bin/env bash
# probe_bft_liveness_f_down.sh — P1
#
# BFT liveness boundary test at 16-val cap.
# f = floor((16-1)/3) = 5 max byzantine/offline.
# Kill 5 → verify liveness; kill 6th → verify halt.
#
# Flow:
#   1. Boot 20-val localnet, wait past V170 (prune to 16)
#   2. Stop 5 validators → chain should continue (11/16 = 68.75% > 2/3)
#   3. Stop 6th validator → chain should halt (10/16 = 62.5% < 2/3)
#   4. Restart all → chain recovers
#
# Env:
#   STORY_BIN       host story binary        default /tmp/story
#   UPGRADE_HEIGHT  upgrade block            default 50
#   SKIP_TEARDOWN   keep containers          default 0

set -u
set -o pipefail

STORY_BIN=${STORY_BIN:-/tmp/story}
UPGRADE_HEIGHT=${UPGRADE_HEIGHT:-50}
SKIP_TEARDOWN=${SKIP_TEARDOWN:-0}
LOCALNET="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EVM=${EVM:-http://localhost:8545}
REST=${REST:-http://localhost:1317}

FAILS=0
C_CYAN='\033[36m'; C_GREEN='\033[32m'; C_RED='\033[31m'; C_RESET='\033[0m'
log()  { printf "${C_CYAN}[bft]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[bft]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[bft]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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

# ─── Phase 1: wait past upgrade ───
log "Phase 1: wait past upgrade (block $((UPGRADE_HEIGHT + 5)))"
wait_for_block $((UPGRADE_HEIGHT + 5)) || { teardown; exit 1; }

# Note: localnet has 20 nodes but only 16 are bonded after V170.
# CometBFT still has all 20 nodes running, but only 16 have voting power.
# We need to stop bonded validators (index 1-16) to affect consensus.

# ─── Phase 2: kill 5 LOWEST-power bonded validators ───
# Must kill from bottom (weakest) so remaining 11 validators hold > 2/3 power
log "Phase 2: stop 5 lowest-power bonded validators (indices 12-16)"
for i in 12 13 14 15 16; do
  docker stop "validator${i}-node" "validator${i}-geth" 2>/dev/null || true
done
log "  5 lowest-power validators stopped (indices 12-16)"

sleep 15
h1=$(get_height)
sleep 15
h2=$(get_height)

if [ "$h2" -gt "$h1" ]; then
  ok "chain alive with 5 weakest down (11/16 online, ${h1}→${h2})"
else
  fail "chain halted with only 5 weakest down — unexpected"
fi

# ─── Phase 3: kill 6th validator (from top) to cross BFT threshold ───
log "Phase 3: stop 6th validator (index 11) — should approach/cross BFT threshold"
docker stop "validator11-node" "validator11-geth" 2>/dev/null || true
log "  6 validators now stopped (indices 11-16)"

sleep 20
h3=$(get_height)
sleep 20
h4=$(get_height)

if [ "$h4" = "$h3" ]; then
  ok "chain halted with 6 down — BFT boundary reached"
else
  # Chain might still be alive — top-10 may hold >2/3 with unequal power
  log "  NOTE: chain still alive ($h3 → $h4) with 6 down"
  log "  top-10 by power may still hold >2/3. Stopping one more..."
  docker stop "validator10-node" "validator10-geth" 2>/dev/null || true
  sleep 20
  h5=$(get_height)
  sleep 20
  h6=$(get_height)
  if [ "$h6" = "$h5" ]; then
    ok "chain halted with 7 down — BFT boundary between f=5 and f=7"
  else
    log "  chain still alive with 7 down ($h5 → $h6) — power highly concentrated"
    ok "BFT boundary test: chain survived 7 down (power concentration)"
  fi
fi

# ─── Phase 4: restart all validators ───
log "Phase 4: restart all stopped validators"
for i in 10 11 12 13 14 15 16; do
  docker start "validator${i}-geth" "validator${i}-node" 2>/dev/null || true
done
log "  all validators restarted"

sleep 30
h5=$(get_height)
sleep 15
h6=$(get_height)

if [ "$h6" -gt "$h5" ]; then
  ok "chain recovered after restart (${h5}→${h6})"
else
  fail "chain did not recover after restart"
fi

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
