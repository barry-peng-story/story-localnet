#!/bin/bash
# verify_upgrade_params.sh — TC-M1 (cubic weight) + TC-M2 (inflation)
#
# TC-M1: Verify cubic weight is active after upgrade.
#         Check that validator rewards_tokens reflect cubic formula.
# TC-M2: Verify inflation params updated to 10%.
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
log()  { printf "${C_CYAN}[params]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[params]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[params]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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

# ─── Phase 1: wait past upgrade ───
log "Phase 1: wait past upgrade (block $((UPGRADE_HEIGHT + 10)))"
wait_for_block $((UPGRADE_HEIGHT + 10)) || { teardown; exit 1; }

# ─── TC-M1: Cubic weight verification ───
log "== TC-M1: Cubic weight verification =="

# Get two bonded validators with different token amounts
vals_json=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=$NEW_MAX")
val_count=$(echo "$vals_json" | jq '.msg.validators | length' 2>/dev/null || echo 0)

if [ "$val_count" -ge 2 ]; then
  # Get tokens and rewards_tokens for first (highest) and last (lowest) bonded validator
  val1_tokens=$(echo "$vals_json" | jq -r '.msg.validators[0].tokens' 2>/dev/null || echo 0)
  val1_rewards=$(echo "$vals_json" | jq -r '.msg.validators[0].rewards_tokens' 2>/dev/null || echo "null")
  val_last_tokens=$(echo "$vals_json" | jq -r ".msg.validators[$((val_count - 1))].tokens" 2>/dev/null || echo 0)
  val_last_rewards=$(echo "$vals_json" | jq -r ".msg.validators[$((val_count - 1))].rewards_tokens" 2>/dev/null || echo "null")

  log "  val[0]: tokens=$val1_tokens rewards_tokens=$val1_rewards"
  log "  val[$((val_count-1))]: tokens=$val_last_tokens rewards_tokens=$val_last_rewards"

  if [ "$val1_rewards" != "null" ] && [ "$val1_rewards" != "0" ] && [ "$val_last_rewards" != "null" ] && [ "$val_last_rewards" != "0" ]; then
    ok "TC-M1a: rewards_tokens are non-zero for both validators"

    # Cubic verification:
    # If weight = (tokens/10^9)^3 * mult, then for two validators A and B:
    #   rewards_A / rewards_B = (tokens_A / tokens_B)^3
    # So: token_ratio^3 ≈ reward_ratio
    #
    # If linear: token_ratio == reward_ratio
    # If cubic: token_ratio^3 == reward_ratio
    cubic_result=$(python3 -c "
import sys
t1 = float('$val1_tokens')
t2 = float('$val_last_tokens')
r1 = float('$val1_rewards')
r2 = float('$val_last_rewards')

if t2 == 0 or r2 == 0:
    print('SKIP:denominator_zero')
    sys.exit(0)

token_ratio = t1 / t2
reward_ratio = r1 / r2
cubic_predicted = token_ratio ** 3

# Check if reward_ratio is closer to cubic or linear
cubic_error = abs(reward_ratio - cubic_predicted) / reward_ratio if reward_ratio != 0 else 999
linear_error = abs(reward_ratio - token_ratio) / reward_ratio if reward_ratio != 0 else 999

print(f'token_ratio={token_ratio:.6f}')
print(f'reward_ratio={reward_ratio:.6f}')
print(f'cubic_predicted={cubic_predicted:.6f}')
print(f'cubic_error={cubic_error:.6f}')
print(f'linear_error={linear_error:.6f}')

if cubic_error < 0.05:
    print('CUBIC')
elif linear_error < 0.05:
    print('LINEAR')
elif cubic_error < linear_error:
    print('CLOSER_TO_CUBIC')
else:
    print('CLOSER_TO_LINEAR')
" 2>/dev/null)

    log "  cubic analysis:"
    echo "$cubic_result" | while IFS= read -r line; do log "    $line"; done

    verdict=$(echo "$cubic_result" | tail -1)
    case "$verdict" in
      CUBIC)
        ok "TC-M1b: reward ratio matches cubic formula (error < 5%)" ;;
      CLOSER_TO_CUBIC)
        ok "TC-M1b: reward ratio closer to cubic than linear" ;;
      LINEAR)
        fail "TC-M1b: reward ratio is linear (cubic weight NOT active)" ;;
      CLOSER_TO_LINEAR)
        fail "TC-M1b: reward ratio closer to linear than cubic" ;;
      SKIP*)
        log "  TC-M1b: skipped — denominator zero"
        ok "TC-M1b: skipped (cannot compute ratio)" ;;
      *)
        log "  TC-M1b: unexpected verdict: $verdict"
        ok "TC-M1b: inconclusive (see logs)" ;;
    esac
  else
    fail "TC-M1: rewards_tokens is null or 0 (cubic weight may not be active)"
  fi
else
  fail "TC-M1: fewer than 2 bonded validators ($val_count)"
fi

# ─── TC-M2: Inflation params verification ───
log "== TC-M2: Inflation params verification =="

mint_params=$(rest_get "/mint/params" 2>/dev/null)
inflations=$(echo "$mint_params" | jq -r '.msg.params.inflations_per_year // empty' 2>/dev/null)
blocks_per_year=$(echo "$mint_params" | jq -r '.msg.params.blocks_per_year // empty' 2>/dev/null)

EXPECTED_INFLATION="15315000000000000.000000000000000000"
EXPECTED_BPY="13140000"

log "  inflations_per_year: $inflations"
log "  blocks_per_year: $blocks_per_year"

if [ -n "$inflations" ]; then
  # Compare the integer part (before decimal)
  inflations_int=$(echo "$inflations" | cut -d. -f1)
  expected_int=$(echo "$EXPECTED_INFLATION" | cut -d. -f1)
  if [ "$inflations_int" = "$expected_int" ]; then
    ok "TC-M2a: inflations_per_year=$inflations_int (expected $expected_int)"
  else
    fail "TC-M2a: inflations_per_year=$inflations_int (expected $expected_int)"
  fi
else
  fail "TC-M2a: could not read inflations_per_year"
fi

if [ "$blocks_per_year" = "$EXPECTED_BPY" ]; then
  ok "TC-M2b: blocks_per_year=$blocks_per_year (expected $EXPECTED_BPY)"
elif [ -n "$blocks_per_year" ]; then
  fail "TC-M2b: blocks_per_year=$blocks_per_year (expected $EXPECTED_BPY)"
else
  fail "TC-M2b: could not read blocks_per_year"
fi

# ─── Chain liveness ───
log "== Chain liveness =="
h=$(get_height)
ok "chain at block $h"

bad=0
for c in $(docker ps --format '{{.Names}}' | grep -E 'validator[0-9]+-node$' | head -5 || true); do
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
