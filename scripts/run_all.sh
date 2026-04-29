#!/usr/bin/env bash
# Orchestrator: runs the full pipeline (steps 1..8) end-to-end.
# Each step auto-persists its outputs into .env, so no manual copy-paste
# is needed. You can also run any single script directly to redo one step.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

run_step() {
  local script="$1"
  local desc="$2"
  echo ""
  echo "############################################################"
  echo "  Running: ${script}"
  echo "  ${desc}"
  echo "############################################################"
  bash "${SCRIPT_DIR}/${script}"
}

run_step 1_check_prereqs.sh    "Check CLIs, resolve project + subnet"
run_step 2_bootstrap_storage.sh "Create bucket and upload training data"
run_step 3_submit_finetune.sh  "Submit fine-tuning job"
run_step 4_watch_finetune.sh   "Wait for training to complete (this can take a while)"
run_step 5_create_endpoint.sh  "Create vLLM serving endpoint"
run_step 6_test_endpoint.sh    "Wait until RUNNING and run a sample inference"
run_step 7_deploy_openclaw.sh  "Deploy OpenClaw serverless gateway"
run_step 8_run_triage.sh       "Triage tickets via OpenClaw, escalate to Telegram"

echo ""
echo "############################################################"
echo "  ✓ Pipeline complete."
echo "    Tear down with: bash scripts/cleanup.sh"
echo "############################################################"
