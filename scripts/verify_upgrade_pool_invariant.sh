#!/bin/bash
# verify_upgrade_pool_invariant.sh
#
# Verifies staking pool token accounting invariants before and after
# V170 upgrade:
#   - bonded_tokens == sum of bonded validators' tokens
#   - total supply (bonded + not_bonded) is conserved across upgrade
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
log()  { printf "${C_CYAN}[pool]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[pool]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[pool]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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

# Sum tokens from a list of validators (JSON from REST API)
sum_tokens() {
  local json=$1
  echo "$json" | jq -r '
    [.msg.validators[].tokens | tonumber] | add // 0
  ' 2>/dev/null || echo 0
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

# ─── Phase 1: pre-upgrade pool invariant ───
log "Phase 1: pre-upgrade pool invariant (block $((UPGRADE_HEIGHT - 5)))"
wait_for_block $((UPGRADE_HEIGHT - 5)) || { teardown; exit 1; }

# Get pool data
pool_pre=$(rest_get "/staking/pool")
pool_bonded_pre=$(echo "$pool_pre" | jq -r '.msg.pool.bonded_tokens // "0"' 2>/dev/null)
pool_not_bonded_pre=$(echo "$pool_pre" | jq -r '.msg.pool.not_bonded_tokens // "0"' 2>/dev/null)

# Sum bonded validators' tokens
bonded_vals_pre=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100")
sum_bonded_pre=$(sum_tokens "$bonded_vals_pre")
bonded_count_pre=$(echo "$bonded_vals_pre" | jq '.msg.validators | length' 2>/dev/null || echo 0)

log "  pool.bonded_tokens:     $pool_bonded_pre"
log "  sum(bonded val tokens): $sum_bonded_pre"
log "  pool.not_bonded_tokens: $pool_not_bonded_pre"
log "  bonded validator count: $bonded_count_pre"

# Check invariant: pool.bonded_tokens ≈ sum of bonded validators' tokens (allow ±1 rounding)
pool_diff_pre=$(python3 -c "print(abs(int('$pool_bonded_pre') - int('$sum_bonded_pre')))" 2>/dev/null || echo 999)
if [ "$pool_diff_pre" -le 1 ]; then
  ok "pre-upgrade: pool.bonded_tokens ≈ sum(bonded validators tokens) (diff=$pool_diff_pre)"
else
  fail "pre-upgrade: pool.bonded_tokens=$pool_bonded_pre != sum=$sum_bonded_pre (diff=$pool_diff_pre)"
fi

# Record total staked
total_pre=$(python3 -c "print(int('$pool_bonded_pre') + int('$pool_not_bonded_pre'))" 2>/dev/null || echo 0)
log "  total staked (bonded + not_bonded): $total_pre"

# ─── Phase 2: post-upgrade pool invariant (after unbonding matures) ───
log "Phase 2: post-upgrade pool invariant (block $((UPGRADE_HEIGHT + 15)))"
wait_for_block $((UPGRADE_HEIGHT + 15)) || { teardown; exit 1; }

pool_post=$(rest_get "/staking/pool")
pool_bonded_post=$(echo "$pool_post" | jq -r '.msg.pool.bonded_tokens // "0"' 2>/dev/null)
pool_not_bonded_post=$(echo "$pool_post" | jq -r '.msg.pool.not_bonded_tokens // "0"' 2>/dev/null)

bonded_vals_post=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100")
sum_bonded_post=$(sum_tokens "$bonded_vals_post")
bonded_count_post=$(echo "$bonded_vals_post" | jq '.msg.validators | length' 2>/dev/null || echo 0)

log "  pool.bonded_tokens:     $pool_bonded_post"
log "  sum(bonded val tokens): $sum_bonded_post"
log "  pool.not_bonded_tokens: $pool_not_bonded_post"
log "  bonded validator count: $bonded_count_post"

# Check invariant: pool.bonded_tokens == sum of bonded validators' tokens
if [ "$pool_bonded_post" = "$sum_bonded_post" ]; then
  ok "post-upgrade: pool.bonded_tokens == sum(bonded validators tokens)"
else
  fail "post-upgrade: pool.bonded_tokens=$pool_bonded_post != sum=$sum_bonded_post"
fi

# Check bonded count
if [ "$bonded_count_post" = "$NEW_MAX" ]; then
  ok "post-upgrade: bonded count = $NEW_MAX"
else
  fail "post-upgrade: bonded count = $bonded_count_post (expected $NEW_MAX)"
fi

# Check bonded_tokens decreased (4 validators removed)
if python3 -c "exit(0 if int('$pool_bonded_post') < int('$pool_bonded_pre') else 1)" 2>/dev/null; then
  ok "post-upgrade: bonded_tokens decreased ($pool_bonded_pre → $pool_bonded_post)"
else
  fail "post-upgrade: bonded_tokens did not decrease"
fi

# Check total staked conservation (bonded + not_bonded should be approximately the same,
# accounting for minting rewards between blocks)
total_post=$(python3 -c "print(int('$pool_bonded_post') + int('$pool_not_bonded_post'))" 2>/dev/null || echo 0)
log "  total staked post: $total_post (pre: $total_pre)"

# Allow small difference due to minting rewards between blocks
diff_pct=$(python3 -c "
pre = int('$total_pre')
post = int('$total_post')
if pre == 0:
    print(100)
else:
    print(abs(post - pre) * 100 / pre)
" 2>/dev/null || echo 100)

if python3 -c "exit(0 if float('$diff_pct') < 1.0 else 1)" 2>/dev/null; then
  ok "total staked conserved (diff=${diff_pct}%, < 1% threshold)"
else
  fail "total staked diverged (diff=${diff_pct}%)"
fi

# ─── Phase 3: no panic ───
log "Phase 3: log scan"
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
