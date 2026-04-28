#!/usr/bin/env bash
# run_all_new_probes.sh — Run all new test scripts sequentially
# Each test gets a clean localnet (network prune + image rebuild)
set -u

LOCALNET="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STORY_BIN=${STORY_BIN:-/tmp/story}
RESULTS=()
TOTAL=0
PASSED=0
FAILED=0

C_CYAN='\033[36m'; C_GREEN='\033[32m'; C_RED='\033[31m'; C_YELLOW='\033[33m'; C_RESET='\033[0m'

run_probe() {
  local name=$1 script=$2
  TOTAL=$((TOTAL + 1))
  printf "\n${C_YELLOW}════════════════════════════════════════${C_RESET}\n"
  printf "${C_YELLOW}[$TOTAL] $name${C_RESET}\n"
  printf "${C_YELLOW}════════════════════════════════════════${C_RESET}\n\n"

  # Clean up
  docker network ls --format '{{.Name}}' | grep story | xargs -r docker network rm 2>/dev/null
  cd "$LOCALNET" && docker build -t story-node:localnet -f Dockerfile.story-node . 2>&1 | tail -1

  # Run
  local start_ts=$(date +%s)
  STORY_BIN="$STORY_BIN" bash "$script" 2>&1
  local rc=$?
  local elapsed=$(( $(date +%s) - start_ts ))

  if [ "$rc" -eq 0 ]; then
    PASSED=$((PASSED + 1))
    RESULTS+=("PASS  $name (${elapsed}s)")
    printf "\n${C_GREEN}✓ $name PASSED (${elapsed}s)${C_RESET}\n"
  else
    FAILED=$((FAILED + 1))
    RESULTS+=("FAIL  $name (${elapsed}s)")
    printf "\n${C_RED}✗ $name FAILED (${elapsed}s)${C_RESET}\n"
  fi
}

echo "Starting all probes at $(date)"
echo "STORY_BIN=$STORY_BIN"
echo ""

# Already passed — skip
# run_probe "TC-P1 Pruning Order" "scripts/verify_upgrade_pruning_order.sh"
# run_probe "TC-P2 Pool Invariant" "scripts/verify_upgrade_pool_invariant.sh"

run_probe "TC-P3 Rewards Distribution" "scripts/verify_upgrade_rewards.sh"
run_probe "TC-P4 EVM Operations" "scripts/verify_upgrade_evm_ops.sh"
run_probe "TC-P5 Post-Upgrade Delegate" "scripts/verify_upgrade_post_delegate.sh"
run_probe "P1-1 Partial Self-Unstake Auto-Sweep" "scripts/probe_partial_self_unstake_auto_sweep.sh"
run_probe "P1-2 Unjail Pruned Validator" "scripts/probe_unjail_pruned_val.sh"
run_probe "P1-3 Slashing Downtime Post-Upgrade" "scripts/probe_slashing_downtime_post_upgrade.sh"
run_probe "P1-4 Governance Quorum at 16-val" "scripts/probe_governance_proposal_16val_quorum.sh"
run_probe "P1-5 BFT Liveness f=5 Down" "scripts/probe_bft_liveness_f_down.sh"
run_probe "P1-6 Token Mass Conservation" "scripts/probe_token_mass_conservation.sh"

# ─── Summary ───
echo ""
echo "════════════════════════════════════════"
echo "SUMMARY: $PASSED/$TOTAL passed, $FAILED failed"
echo "════════════════════════════════════════"
for r in "${RESULTS[@]}"; do
  if [[ "$r" == PASS* ]]; then
    printf "${C_GREEN}  %s${C_RESET}\n" "$r"
  else
    printf "${C_RED}  %s${C_RESET}\n" "$r"
  fi
done
echo ""

[ "$FAILED" -eq 0 ] && exit 0 || exit 1
