#!/bin/bash
# verify_upgrade_post_delegate.sh
#
# Verifies that staking operations (delegate/undelegate) work normally
# after the V170 MaxValidators reduction.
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
log()  { printf "${C_CYAN}[dlgt]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[dlgt]${C_RESET} PASS  %s\n" "$*"; }
fail() { printf "${C_RED}[dlgt]${C_RESET} FAIL  %s\n" "$*"; FAILS=$((FAILS + 1)); }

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

[ -f "$META" ] || { fail "$META missing"; teardown; exit 1; }

# ─── Phase 1: wait past upgrade ───
log "Phase 1: wait past upgrade (block $((UPGRADE_HEIGHT + 5)))"
wait_for_block $((UPGRADE_HEIGHT + 5)) || { teardown; exit 1; }

# Pick the top bonded validator (val-1) as delegate target
val1_op=$(jq -r '.[] | select(.index == 1) | .validator_address' "$META")
val1_evm=$(jq -r '.[] | select(.index == 1) | .evm_address' "$META")
log "  target validator: $val1_op (evm: $val1_evm)"

# Query uses EVM address — REST API returns EVM-format operator addresses
# Get val-1 from the bonded list by matching evm_address
tokens_before=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100" \
  | python3 -c "
import json, sys
data = json.load(sys.stdin)
for v in data.get('msg', {}).get('validators', []):
    if v.get('operator_address','').lower() == '${val1_evm}'.lower():
        print(v.get('tokens', '0'))
        break
else:
    print('0')
" 2>/dev/null || echo "0")
log "  val-1 tokens before delegate: $tokens_before"

# Record pre-delegate pool
pool_before=$(rest_get "/staking/pool" | jq -r '.msg.pool.bonded_tokens // "0"' 2>/dev/null)
log "  pool bonded_tokens before: $pool_before"

# ─── Phase 2: delegate to val-1 ───
log "Phase 2: delegate 1024 IP to val-1 (min stake = 1024 IP)"

PRIVATE_KEY="$ANVIL_PK" $STORY_BIN validator stake \
  --validator-pubkey "$(jq -r '.[] | select(.index == 1) | .pubkey_base64' "$META" | base64 -d | xxd -p -c 66)" \
  --stake 1024000000000000000000 \
  --staking-period flexible \
  --rpc "$EVM" \
  --chain-id "$CHAIN_ID" 2>&1 | tail -3

# Wait for tx to be included
sleep 10

tokens_after_delegate=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100" \
  | python3 -c "
import json, sys
data = json.load(sys.stdin)
for v in data.get('msg', {}).get('validators', []):
    if v.get('operator_address','').lower() == '${val1_evm}'.lower():
        print(v.get('tokens', '0'))
        break
else:
    print('0')
" 2>/dev/null || echo "0")
log "  val-1 tokens after delegate: $tokens_after_delegate"

# Tokens should increase
if python3 -c "exit(0 if int('$tokens_after_delegate') > int('$tokens_before') else 1)" 2>/dev/null; then
  ok "delegate: val-1 tokens increased ($tokens_before → $tokens_after_delegate)"
else
  fail "delegate: val-1 tokens did not increase ($tokens_before → $tokens_after_delegate)"
fi

# Bonded count should still be NEW_MAX
bonded=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100" \
  | jq '.msg.validators | length' 2>/dev/null || echo 0)
if [ "$bonded" = "$NEW_MAX" ]; then
  ok "delegate: bonded count still $NEW_MAX"
else
  fail "delegate: bonded count $bonded (expected $NEW_MAX)"
fi

# ─── Phase 3: undelegate from val-1 ───
log "Phase 3: undelegate 1024 IP from val-1"

PRIVATE_KEY="$ANVIL_PK" $STORY_BIN validator unstake \
  --validator-pubkey "$(jq -r '.[] | select(.index == 1) | .pubkey_base64' "$META" | base64 -d | xxd -p -c 66)" \
  --unstake 1024000000000000000000 \
  --delegation-id 0 \
  --rpc "$EVM" \
  --chain-id "$CHAIN_ID" 2>&1 | tail -3

# Wait for tx + unbonding (10s on localnet)
sleep 20

tokens_after_unstake=$(rest_get "/staking/validators?status=BOND_STATUS_BONDED&pagination.limit=100" \
  | python3 -c "
import json, sys
data = json.load(sys.stdin)
for v in data.get('msg', {}).get('validators', []):
    if v.get('operator_address','').lower() == '${val1_evm}'.lower():
        print(v.get('tokens', '0'))
        break
else:
    print('0')
" 2>/dev/null || echo "0")
log "  val-1 tokens after unstake: $tokens_after_unstake"

# Tokens should decrease from post-delegate
if python3 -c "exit(0 if int('$tokens_after_unstake') < int('$tokens_after_delegate') else 1)" 2>/dev/null; then
  ok "unstake: val-1 tokens decreased ($tokens_after_delegate → $tokens_after_unstake)"
else
  fail "unstake: val-1 tokens did not decrease ($tokens_after_delegate → $tokens_after_unstake)"
fi

# ─── Phase 4: chain liveness ───
log "Phase 4: chain liveness"
h_before=$(get_height)
sleep 10
h_after=$(get_height)
if [ "$h_after" -gt "$h_before" ]; then
  ok "chain progressed $h_before → $h_after"
else
  fail "chain stuck at $h_before"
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
