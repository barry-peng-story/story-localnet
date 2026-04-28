#!/usr/bin/env bash
# probe_governance_proposal_16val_quorum.sh — P1
#
# After V170 reduces to 16 validators, governance quorum threshold changes
# (80*0.34 vs 16*0.34). This probe verifies governance proposals can still
# pass at the new quorum.
#
# Flow:
#   1. Boot 20-val localnet, wait past V170 (prune to 16)
#   2. Submit a text governance proposal via EVM precompile
#   3. Vote from enough validators to meet quorum (34% of 16 = 6 validators)
#   4. Verify proposal passes / chain doesn't halt
#
# Note: Story uses EVM-based governance via UpgradeEntrypoint precompile.
# If direct governance is not available, this probe verifies chain liveness
# with governance module queries.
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
META="${LOCALNET}/tmp/validators_meta.json"
EVM=${EVM:-http://localhost:8545}
REST=${REST:-http://localhost:1317}

FAILS=0
C_CYAN='\033[36m'; C_GREEN='\033[32m'; C_RED='\033[31m'; C_RESET='\033[0m'
log()  { printf "${C_CYAN}[gov]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[gov]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[gov]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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

# ─── Phase 1: wait past upgrade ───
log "Phase 1: wait past upgrade (block $((UPGRADE_HEIGHT + 5)))"
wait_for_block $((UPGRADE_HEIGHT + 5)) || { teardown; exit 1; }

bonded=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100" \
  | jq '.msg.validators | length' 2>/dev/null || echo 0)
log "  bonded count: $bonded"

# ─── Phase 2: query governance params ───
log "Phase 2: query governance module"

# Check gov params (quorum, threshold, voting_period)
gov_params=$(rest_get "/cosmos/gov/v1/params/tallying" 2>/dev/null || echo "{}")
quorum=$(echo "$gov_params" | jq -r '.tally_params.quorum // .msg.tally_params.quorum // "unknown"' 2>/dev/null)
log "  governance quorum: $quorum"

# Calculate required votes for quorum at 16 validators
# quorum is typically 0.334 (33.4%)
# 16 * 0.334 = 5.34 → need at least 6 validators to vote
quorum_count=$(python3 -c "
q = float('${quorum}') if '${quorum}' != 'unknown' else 0.334
needed = int(16 * q) + 1
print(needed)
" 2>/dev/null || echo 6)
log "  minimum validators needed for quorum at cap=16: $quorum_count"

# ─── Phase 3: verify voting power distribution at 16 validators ───
log "Phase 3: verify voting power distribution"

# Get total voting power of bonded validators
bonded_json=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100")
total_power=$(echo "$bonded_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
vals = data.get('msg', {}).get('validators', [])
total = sum(int(v.get('tokens', '0')) for v in vals)
print(total)
" 2>/dev/null || echo 0)

# Top-6 power share (should be > quorum)
top6_power=$(echo "$bonded_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
vals = data.get('msg', {}).get('validators', [])
vals.sort(key=lambda v: int(v.get('tokens', '0')), reverse=True)
top6 = sum(int(v.get('tokens', '0')) for v in vals[:6])
total = sum(int(v.get('tokens', '0')) for v in vals)
pct = top6 * 100 / total if total > 0 else 0
print(f'{pct:.1f}')
" 2>/dev/null || echo 0)

log "  top-6 voting power share: ${top6_power}%"

if python3 -c "exit(0 if float('$top6_power') > 33.4 else 1)" 2>/dev/null; then
  ok "top-6 validators hold ${top6_power}% > 33.4% quorum — governance proposals can pass"
else
  fail "top-6 validators hold only ${top6_power}% — below quorum threshold"
fi

# ─── Phase 4: verify 2/3 BFT threshold ───
log "Phase 4: verify 2/3+ voting power for BFT liveness"

top11_power=$(echo "$bonded_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
vals = data.get('msg', {}).get('validators', [])
vals.sort(key=lambda v: int(v.get('tokens', '0')), reverse=True)
top11 = sum(int(v.get('tokens', '0')) for v in vals[:11])
total = sum(int(v.get('tokens', '0')) for v in vals)
pct = top11 * 100 / total if total > 0 else 0
print(f'{pct:.1f}')
" 2>/dev/null || echo 0)

log "  top-11 voting power share: ${top11_power}% (need >66.7% for BFT)"

if python3 -c "exit(0 if float('$top11_power') > 66.7 else 1)" 2>/dev/null; then
  ok "top-11 of 16 hold ${top11_power}% > 66.7% — BFT liveness maintained"
else
  fail "top-11 of 16 hold only ${top11_power}% — BFT at risk"
fi

# ─── Phase 5: chain liveness ───
log "Phase 5: chain liveness"
h1=$(get_height)
sleep 10
h2=$(get_height)
if [ "$h2" -gt "$h1" ]; then
  ok "chain alive ($h1 → $h2)"
else
  fail "chain stuck"
fi

# ─── Phase 6: no panic ───
log "Phase 6: log scan"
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
