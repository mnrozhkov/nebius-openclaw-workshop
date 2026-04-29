#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

step_header 4 "Watch fine-tuning job and capture RUN_ID"

load_env
require_cmd nebius
require_cmd aws
require_cmd jq

: "${BUCKET_NAME:?BUCKET_NAME is required (run 2_bootstrap_storage.sh first)}"
: "${TRAIN_OUTPUT_PREFIX:?TRAIN_OUTPUT_PREFIX is required}"
: "${TRAIN_JOB_NAME:?TRAIN_JOB_NAME is required}"

PROJECT_ID="$(resolve_project_id)"

# Allow JOB_ID via positional arg (helps when watching an older run) or env.
JOB_ID="${1:-${JOB_ID:-}}"
if [[ -z "$JOB_ID" ]]; then
  if ! resolve_resource_id 'ai job' JOB_ID JOB_ID TRAIN_JOB_NAME; then
    echo "  ✗ No job named '$TRAIN_JOB_NAME' found. Run 3_submit_finetune.sh first." >&2
    exit 1
  fi
fi
echo "  watching_job_id=$JOB_ID"

# Poll every 15s, up to 30 minutes.
for _ in {1..120}; do
  STATE="$(nebius ai job get "$JOB_ID" --format json | json_get '.status.state')"
  echo "  state=$STATE"
  if [[ "$STATE" == "COMPLETED" ]]; then
    break
  fi
  if [[ "$STATE" == "FAILED" || "$STATE" == "CANCELLED" ]]; then
    echo "  ✗ Job ended unsuccessfully (state=$STATE). Last 200 log lines:"
    nebius ai job logs "$JOB_ID" | tail -n 200 || true
    exit 1
  fi
  sleep 15
done

# Pass --endpoint-url so aws s3 ls works against Nebius S3.
LATEST_RUN="$(aws s3 ls "s3://$BUCKET_NAME/$TRAIN_OUTPUT_PREFIX/" \
  --endpoint-url "$S3_ENDPOINT" \
  | awk '{print $2}' | sed 's#/##' | grep '^run-' | sort | tail -n1 || true)"

if [[ -z "$LATEST_RUN" ]]; then
  echo "  ✗ No run-* folder found under s3://$BUCKET_NAME/$TRAIN_OUTPUT_PREFIX/"
  exit 1
fi

echo ""
echo "  ✓ Latest run: $LATEST_RUN"
save_env RUN_ID "$LATEST_RUN"

echo ""
echo "── Run artifacts ──────────────────────────────────────"
aws s3 ls "s3://$BUCKET_NAME/$TRAIN_OUTPUT_PREFIX/$LATEST_RUN/" \
  --recursive \
  --endpoint-url "$S3_ENDPOINT" \
  | tail -n 20

echo ""
echo "Next: bash scripts/5_create_endpoint.sh"
