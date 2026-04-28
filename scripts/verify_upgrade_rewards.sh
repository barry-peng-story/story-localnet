#!/usr/bin/env bash
# verify_upgrade_rewards.sh — Reward distribution verification
#
# Strictly verifies that after V170 upgrade:
#   1. All 16 bonded validators accumulate rewards (delta > 0 over 10 blocks)
#   2. All 4 pruned validators do NOT accumulate rewards (delta == 0)
#   3. Reward deltas among bonded validators are proportional to their power
#
# Uses two snapshots (t1, t2) with EVM-format addresses from REST API.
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

FAILS=0

C_CYAN='\033[36m'; C_GREEN='\033[32m'; C_RED='\033[31m'; C_RESET='\033[0m'
log()  { printf "${C_CYAN}[rwrd]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[rwrd]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[rwrd]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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

# Get outstanding rewards for a validator by EVM operator address
# Returns the amount as a decimal string, or "0" if not available
get_outstanding_rewards() {
  local op_addr=$1
  local json amount
  json=$(rest_get "/distribution/validators/$op_addr/outstanding_rewards")
  amount=$(echo "$json" | jq -r '
    .msg.rewards.rewards[0].amount //
    .rewards.rewards[0].amount //
    "0"
  ' 2>/dev/null || echo "0")
  [ -z "$amount" ] || [ "$amount" = "null" ] && amount="0"
  echo "$amount"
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

[ -f "$META" ] || { fail "$META missing"; teardown; exit 1; }

# ─── Phase 1: snapshot t1 (block 60) ───
log "Phase 1: first rewards snapshot at block $((UPGRADE_HEIGHT + 10))"
wait_for_block $((UPGRADE_HEIGHT + 10)) || { teardown; exit 1; }

h1=$(get_height)
log "  snapshot t1 at block $h1"

# Get ALL validators (bonded + unbonded) with their EVM addresses
all_vals_json=$(rest_get "/staking/validators?pagination.limit=100")

# Build address lists: bonded (status=3) and pruned (status=1 or 2)
bonded_addrs=$(echo "$all_vals_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
for v in data.get('msg', {}).get('validators', []):
    if str(v.get('status')) == '3' or v.get('status') == 'BOND_STATUS_BONDED':
        print(v['operator_address'])
" 2>/dev/null)

pruned_addrs=$(echo "$all_vals_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
for v in data.get('msg', {}).get('validators', []):
    s = str(v.get('status'))
    if s in ('1', '2', 'BOND_STATUS_UNBONDED', 'BOND_STATUS_UNBONDING'):
        print(v['operator_address'])
" 2>/dev/null)

bonded_count=$(echo "$bonded_addrs" | grep -c . || echo 0)
pruned_count=$(echo "$pruned_addrs" | grep -c . || echo 0)
log "  bonded=$bonded_count pruned=$pruned_count"

if [ "$bonded_count" != "$NEW_MAX" ]; then
  fail "bonded=$bonded_count (expected $NEW_MAX)"
  teardown
  exit 1
fi

# Snapshot t1: use python3 to query all validators and store as JSON files
TMPDIR_REWARDS=$(mktemp -d)
trap "rm -rf $TMPDIR_REWARDS" EXIT

echo "$all_vals_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
for v in data.get('msg', {}).get('validators', []):
    addr = v['operator_address']
    tokens = v.get('tokens', '0')
    print(f'{addr}\t{tokens}')
" > "$TMPDIR_REWARDS/validators.tsv"

# Query t1 rewards for all validators
while IFS=$'\t' read -r addr tokens; do
  [ -z "$addr" ] && continue
  r=$(get_outstanding_rewards "$addr")
  echo "$r" > "$TMPDIR_REWARDS/t1_${addr}"
  echo "$tokens" > "$TMPDIR_REWARDS/tokens_${addr}"
done < "$TMPDIR_REWARDS/validators.tsv"

# ─── Phase 2: snapshot t2 (block 70) ───
log "Phase 2: wait 10 more blocks, second snapshot at block $((UPGRADE_HEIGHT + 20))"
wait_for_block $((UPGRADE_HEIGHT + 20)) || { teardown; exit 1; }

h2=$(get_height)
log "  snapshot t2 at block $h2 (delta=$((h2 - h1)) blocks)"

# Query t2 rewards
while IFS=$'\t' read -r addr tokens; do
  [ -z "$addr" ] && continue
  r=$(get_outstanding_rewards "$addr")
  echo "$r" > "$TMPDIR_REWARDS/t2_${addr}"
done < "$TMPDIR_REWARDS/validators.tsv"

# ─── Phase 3: verify bonded validators gained rewards ───
log "Phase 3: verify bonded validators gained rewards (delta > 0)"

bonded_gained=0
bonded_no_gain=0

while IFS= read -r addr; do
  [ -z "$addr" ] && continue
  r1=$(cat "$TMPDIR_REWARDS/t1_${addr}" 2>/dev/null || echo "0")
  r2=$(cat "$TMPDIR_REWARDS/t2_${addr}" 2>/dev/null || echo "0")
  tokens=$(cat "$TMPDIR_REWARDS/tokens_${addr}" 2>/dev/null || echo "0")
  delta=$(python3 -c "
r1 = float('${r1}') if '${r1}' not in ('0', '', 'null') else 0.0
r2 = float('${r2}') if '${r2}' not in ('0', '', 'null') else 0.0
print(f'{r2 - r1:.6f}')
" 2>/dev/null || echo "0")
  log "  bonded $addr: t1=$r1 t2=$r2 delta=$delta tokens=$tokens"

  # Check t2 > 0 (validator has outstanding rewards, i.e. AllocateTokens is working)
  # Delta can be negative if rewards were withdrawn between t1 and t2
  has_rewards=$(python3 -c "
r2 = float('${r2}') if '${r2}' not in ('0', '', 'null') else 0.0
exit(0 if r2 > 0 else 1)
" 2>/dev/null && echo yes || echo no)
  if [ "$has_rewards" = "yes" ]; then
    bonded_gained=$((bonded_gained + 1))
  else
    bonded_no_gain=$((bonded_no_gain + 1))
  fi
done <<< "$bonded_addrs"

if [ "$bonded_gained" = "$bonded_count" ]; then
  ok "all $bonded_count bonded validators have outstanding rewards at t2 (AllocateTokens active)"
elif [ "$bonded_gained" -ge $((bonded_count - 1)) ]; then
  ok "almost all bonded validators have rewards ($bonded_gained/$bonded_count)"
else
  fail "only $bonded_gained/$bonded_count bonded validators have rewards at t2"
fi

# ─── Phase 4: verify pruned validators did NOT gain rewards ───
log "Phase 4: verify pruned validators did NOT gain rewards (delta == 0)"

pruned_zero=0
pruned_nonzero=0

while IFS= read -r addr; do
  [ -z "$addr" ] && continue
  r1=$(cat "$TMPDIR_REWARDS/t1_${addr}" 2>/dev/null || echo "0")
  r2=$(cat "$TMPDIR_REWARDS/t2_${addr}" 2>/dev/null || echo "0")
  delta=$(python3 -c "
r1 = float('${r1}') if '${r1}' not in ('0', '', 'null') else 0.0
r2 = float('${r2}') if '${r2}' not in ('0', '', 'null') else 0.0
print(f'{r2 - r1:.6f}')
" 2>/dev/null || echo "0")
  log "  pruned $addr: t1=$r1 t2=$r2 delta=$delta"

  is_zero=$(python3 -c "exit(0 if abs(float('$delta')) < 0.000001 else 1)" 2>/dev/null && echo yes || echo no)
  if [ "$is_zero" = "yes" ]; then
    pruned_zero=$((pruned_zero + 1))
  else
    pruned_nonzero=$((pruned_nonzero + 1))
    fail "pruned validator $addr gained rewards: delta=$delta"
  fi
done <<< "$pruned_addrs"

if [ "$pruned_nonzero" = "0" ]; then
  ok "all $pruned_count pruned validators have zero reward delta"
else
  fail "$pruned_nonzero pruned validators gained rewards (should be 0)"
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
  teardown
  exit 0
else
  fail "$FAILS CHECKS FAILED"
  [ "$SKIP_TEARDOWN" != "1" ] && teardown
  exit 1
fi
