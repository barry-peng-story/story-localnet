#!/bin/bash
# verify_upgrade_pruning_order.sh
#
# Verifies that the LOWEST power validators are the ones pruned,
# not random or highest-power validators.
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
log()  { printf "${C_CYAN}[order]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[order]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[order]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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

# ─── Phase 1: pre-upgrade — record validator ranking ───
log "Phase 1: record pre-upgrade validator ranking (block $((UPGRADE_HEIGHT - 5)))"
wait_for_block $((UPGRADE_HEIGHT - 5)) || { teardown; exit 1; }

# Get all bonded validators sorted by tokens (descending)
pre_vals_json=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100")
pre_count=$(echo "$pre_vals_json" | jq '.msg.validators | length' 2>/dev/null || echo 0)

if [ "$pre_count" != "$N" ]; then
  fail "pre-upgrade bonded=$pre_count (expected $N)"
  teardown
  exit 1
fi

# Sort by tokens descending, extract operator_address
# Use python3 for reliable large-number sorting
pre_sorted=$(echo "$pre_vals_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
vals = data.get('msg', {}).get('validators', [])
vals.sort(key=lambda v: int(v.get('tokens', '0')), reverse=True)
for v in vals:
    print(v['operator_address'])
" 2>/dev/null)

# Expected top-16 (should remain bonded)
expected_bonded=$(echo "$pre_sorted" | head -"$NEW_MAX" | sort)
# Expected bottom-4 (should be pruned)
expected_pruned=$(echo "$pre_sorted" | tail -$((N - NEW_MAX)) | sort)

log "  pre-upgrade: $pre_count bonded validators"
log "  expected to remain bonded: top $NEW_MAX by tokens"
log "  expected to be pruned: bottom $((N - NEW_MAX)) by tokens"

# Show the boundary
rank16_tokens=$(echo "$pre_vals_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
vals = data.get('msg', {}).get('validators', [])
vals.sort(key=lambda v: int(v.get('tokens', '0')), reverse=True)
print(vals[${NEW_MAX}-1].get('tokens', '?') if len(vals) >= ${NEW_MAX} else '?')
" 2>/dev/null)
rank17_tokens=$(echo "$pre_vals_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
vals = data.get('msg', {}).get('validators', [])
vals.sort(key=lambda v: int(v.get('tokens', '0')), reverse=True)
print(vals[${NEW_MAX}].get('tokens', '?') if len(vals) > ${NEW_MAX} else '?')
" 2>/dev/null)
log "  rank-16 tokens: $rank16_tokens"
log "  rank-17 tokens: $rank17_tokens"

# ─── Phase 2: post-upgrade — verify pruning order ───
log "Phase 2: verify pruning order (block $((UPGRADE_HEIGHT + 5)))"
wait_for_block $((UPGRADE_HEIGHT + 5)) || { teardown; exit 1; }

post_bonded_json=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100")
post_bonded_count=$(echo "$post_bonded_json" | jq '.msg.validators | length' 2>/dev/null || echo 0)
post_bonded_addrs=$(echo "$post_bonded_json" | jq -r '.msg.validators[].operator_address' 2>/dev/null | sort)

# Check bonded count
if [ "$post_bonded_count" = "$NEW_MAX" ]; then
  ok "post-upgrade bonded=$post_bonded_count (expected $NEW_MAX)"
else
  fail "post-upgrade bonded=$post_bonded_count (expected $NEW_MAX)"
fi

# Check that the top-16 by pre-upgrade power are all still bonded
match_count=0
mismatch_count=0
while IFS= read -r addr; do
  if echo "$post_bonded_addrs" | grep -qF "$addr"; then
    match_count=$((match_count + 1))
  else
    fail "expected bonded validator $addr is NOT bonded post-upgrade"
    mismatch_count=$((mismatch_count + 1))
  fi
done <<< "$expected_bonded"

if [ "$match_count" = "$NEW_MAX" ] && [ "$mismatch_count" = "0" ]; then
  ok "all top-$NEW_MAX validators by tokens remain bonded"
else
  fail "only $match_count/$NEW_MAX expected validators are bonded"
fi

# Check that the bottom-4 are all pruned (UNBONDING or UNBONDED)
pruned_ok=0
pruned_fail=0
while IFS= read -r addr; do
  if echo "$post_bonded_addrs" | grep -qF "$addr"; then
    fail "expected pruned validator $addr is still BONDED"
    pruned_fail=$((pruned_fail + 1))
  else
    pruned_ok=$((pruned_ok + 1))
  fi
done <<< "$expected_pruned"

if [ "$pruned_ok" = "$((N - NEW_MAX))" ] && [ "$pruned_fail" = "0" ]; then
  ok "all bottom-$((N - NEW_MAX)) validators by tokens were pruned"
else
  fail "$pruned_fail validators that should have been pruned are still bonded"
fi

# ─── Phase 3: verify bonded set is exact match ───
log "Phase 3: verify bonded set is exact match"
if [ "$expected_bonded" = "$post_bonded_addrs" ]; then
  ok "bonded set exactly matches pre-upgrade top-$NEW_MAX"
else
  fail "bonded set does not match pre-upgrade top-$NEW_MAX"
  log "  expected: $(echo "$expected_bonded" | head -3)..."
  log "  actual:   $(echo "$post_bonded_addrs" | head -3)..."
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
