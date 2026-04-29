#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

step_header 3 "Submit fine-tuning job (Axolotl on GPU)"

load_env
require_cmd nebius
require_cmd jq

: "${BUCKET_ID:?BUCKET_ID is required (run 2_bootstrap_storage.sh first)}"
: "${BUCKET_NAME:?BUCKET_NAME is required (run 2_bootstrap_storage.sh first)}"
: "${TRAIN_JOB_NAME:?TRAIN_JOB_NAME is required}"
: "${TRAIN_IMAGE:?TRAIN_IMAGE is required}"
: "${TRAIN_PLATFORM:?TRAIN_PLATFORM is required}"
: "${TRAIN_PRESET:?TRAIN_PRESET is required}"
: "${TRAIN_DISK_SIZE:?TRAIN_DISK_SIZE is required}"
: "${BUCKET_MOUNT_PATH:?BUCKET_MOUNT_PATH is required}"

PROJECT_ID="$(resolve_project_id)"
SUBNET_ID="$(resolve_subnet_id)"
JOB_NAME="$TRAIN_JOB_NAME"

FORCE_MODE=0
if is_force_mode "$@"; then
  FORCE_MODE=1
  echo "  --force: existing job (if any) will be deleted before re-creating"
fi

cat <<EOF
── variables used by this script ──────────────────────
  PROJECT_ID=$PROJECT_ID
  SUBNET_ID=$SUBNET_ID
  BUCKET_ID=$BUCKET_ID
  BUCKET_NAME=$BUCKET_NAME
  TRAIN_JOB_NAME=$TRAIN_JOB_NAME
  TRAIN_IMAGE=$TRAIN_IMAGE
  TRAIN_PLATFORM=$TRAIN_PLATFORM
  TRAIN_PRESET=$TRAIN_PRESET
  TRAIN_DISK_SIZE=$TRAIN_DISK_SIZE
  BUCKET_MOUNT_PATH=$BUCKET_MOUNT_PATH
EOF

# Idempotent reuse: prefer the JOB_ID stored in .env; only fall back to
# name lookup if it's missing/stale. Ambiguous name → resolve_resource_id
# refuses to guess and asks the user to pin JOB_ID.
EXISTING_JOB_ID=""
HAS_EXISTING=0
if resolve_resource_id 'ai job' EXISTING_JOB_ID JOB_ID TRAIN_JOB_NAME; then
  HAS_EXISTING=1
fi

if [[ "$HAS_EXISTING" == "1" && "$FORCE_MODE" == "1" ]]; then
  echo ""
  echo "  --force: deleting existing job $EXISTING_JOB_ID before re-creating"
  nebius ai job delete "$EXISTING_JOB_ID" || true
  save_env JOB_ID ""
  wait_resource_deleted 'ai job' "$EXISTING_JOB_ID" 3 || true
  # fall through to create
elif [[ "$HAS_EXISTING" == "1" ]]; then
  echo ""
  echo "  ✓ Reusing existing job: $EXISTING_JOB_ID (name=$JOB_NAME)"
  STATE="$(nebius ai job get "$EXISTING_JOB_ID" --format json | json_get '.status.state')"
  echo "    state=$STATE"
  save_env JOB_ID "$EXISTING_JOB_ID"
  echo ""
  echo "    Re-run with --force (or FORCE=1) to delete and create a fresh job."
  echo "Next: bash scripts/4_watch_finetune.sh"
  exit 0
fi

echo ""
echo "── Creating new training job ──────────────────────────"

# Inside the container: Axolotl writes checkpoints to /workspace/output, which
# we then copy under /workspace/data/$TRAIN_OUTPUT_PREFIX/$RUN_ID so the
# serving endpoint can mount the same bucket and load the LoRA adapter.
ARGS='-c "RUN_ID=run-$(date +%Y%m%d-%H%M%S); axolotl train /workspace/data/config.yaml && mkdir -p /workspace/data/output/$RUN_ID && cp -r /workspace/output/. /workspace/data/output/$RUN_ID"'
echo "  container args: $ARGS"

JOB_JSON=""
if ! nebius_capture_json JOB_JSON \
    ai job create \
    --parent-id "$PROJECT_ID" \
    --name "$JOB_NAME" \
    --subnet-id "$SUBNET_ID" \
    --image "$TRAIN_IMAGE" \
    --platform "$TRAIN_PLATFORM" \
    --preset "$TRAIN_PRESET" \
    --disk-size "$TRAIN_DISK_SIZE" \
    --volume "$BUCKET_ID:$BUCKET_MOUNT_PATH" \
    --container-command bash \
    --args "$ARGS" \
    --preemptible \
    --format json; then
  echo "" >&2
  echo "  The job may have been created server-side anyway (the create call" >&2
  echo "  returned, but its output wasn't valid JSON)." >&2
  echo "  Re-run this script — it will look up the job by name and reuse it:" >&2
  echo "    bash scripts/3_submit_finetune.sh" >&2
  exit 1
fi

JOB_ID="$(echo "$JOB_JSON" | json_get '.metadata.id')"
STATE="$(echo "$JOB_JSON" | json_get '.status.state // "UNKNOWN"')"

echo "  ✓ Job created"
echo "    job_id=$JOB_ID"
echo "    state=$STATE"
save_env JOB_ID "$JOB_ID"

echo ""
echo "Next: bash scripts/4_watch_finetune.sh"
