#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

step_header 8 "Triage support tickets via OpenClaw + escalate to Telegram"

load_env
require_cmd python3

: "${OPENCLAW_PUBLIC_ENDPOINT:?OPENCLAW_PUBLIC_ENDPOINT is required (run 7_deploy_openclaw.sh first)}"
: "${OPENCLAW_GATEWAY_TOKEN:?OPENCLAW_GATEWAY_TOKEN is required (run 7_deploy_openclaw.sh first)}"

if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then
  echo "  ⚠  TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID are not set -- escalations will be skipped."
  echo "     Fill them in .env to receive alerts. Continuing anyway..."
fi

TICKETS_CSV="${TRIAGE_TICKETS_CSV:-$ROOT_DIR/support_tickets.csv}"
RESULTS_DIR="${TRIAGE_RESULTS_DIR:-$ROOT_DIR}"

if [[ ! -f "$TICKETS_CSV" ]]; then
  echo "  ✗ Tickets CSV not found: $TICKETS_CSV" >&2
  exit 1
fi

echo "  tickets:    $TICKETS_CSV"
echo "  results to: $RESULTS_DIR"
echo "  openclaw:   http://$OPENCLAW_PUBLIC_ENDPOINT"
echo ""

# triage_runner.py reads OPENCLAW_PUBLIC_ENDPOINT, OPENCLAW_GATEWAY_TOKEN,
# TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID from the environment we already loaded.
TRIAGE_TICKETS_CSV="$TICKETS_CSV" \
TRIAGE_RESULTS_DIR="$RESULTS_DIR" \
  python3 "$(dirname "$0")/triage_runner.py"

echo ""
echo "  ✓ Triage complete."
echo "    Outputs: $RESULTS_DIR/triage_results.json, $RESULTS_DIR/triage_results.csv"
