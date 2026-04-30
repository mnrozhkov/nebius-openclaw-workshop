#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

step_header 5 "Create vLLM serving endpoint with LoRA adapter"

load_env
require_cmd nebius
require_cmd jq
require_cmd openssl

: "${ENDPOINT_NAME:?ENDPOINT_NAME is required}"
: "${ENDPOINT_IMAGE:?ENDPOINT_IMAGE is required}"
: "${ENDPOINT_PLATFORM:?ENDPOINT_PLATFORM is required}"
: "${ENDPOINT_PRESET:?ENDPOINT_PRESET is required}"
: "${ENDPOINT_PORT:?ENDPOINT_PORT is required}"
: "${ENDPOINT_MODEL:?ENDPOINT_MODEL is required}"
: "${ENDPOINT_LORA_NAME:?ENDPOINT_LORA_NAME is required}"
: "${ENDPOINT_CHECKPOINT:?ENDPOINT_CHECKPOINT is required}"
: "${BUCKET_NAME:?BUCKET_NAME is required (run 2_bootstrap_storage.sh first)}"
: "${BUCKET_MOUNT_PATH:?BUCKET_MOUNT_PATH is required}"
: "${TRAIN_OUTPUT_PREFIX:?TRAIN_OUTPUT_PREFIX is required}"
: "${RUN_ID:?RUN_ID is required (run 4_watch_finetune.sh first)}"

PROJECT_ID="$(resolve_project_id)"
SUBNET_ID="$(resolve_subnet_id)"

FORCE_MODE=0
if is_force_mode "$@"; then
  FORCE_MODE=1
  echo "  --force: existing endpoint (if any) will be deleted before re-creating"
fi

# Resolve BUCKET_ID if not already in env (e.g. user filled BUCKET_NAME manually).
if [[ -z "${BUCKET_ID:-}" ]]; then
  if ! resolve_resource_id 'storage bucket' BUCKET_ID BUCKET_ID BUCKET_NAME; then
    echo "  ✗ Bucket '$BUCKET_NAME' not found. Run 2_bootstrap_storage.sh first." >&2
    exit 1
  fi
  save_env BUCKET_ID "$BUCKET_ID"
fi

# Reuse existing endpoint (idempotent re-runs). Prefer ENDPOINT_ID from .env;
# resolve_resource_id refuses to guess on duplicate names.
EXISTING_ID=""
HAS_EXISTING=0
if resolve_resource_id 'ai endpoint' EXISTING_ID ENDPOINT_ID ENDPOINT_NAME; then
  HAS_EXISTING=1
fi

if [[ "$HAS_EXISTING" == "1" && "$FORCE_MODE" == "1" ]]; then
  echo ""
  echo "  --force: deleting existing endpoint $EXISTING_ID before re-creating"
  nebius ai endpoint delete "$EXISTING_ID" || true
  save_env ENDPOINT_ID ""
  save_env AUTH_TOKEN ""
  save_env ENDPOINT_PUBLIC_ENDPOINT ""
  # Endpoints often refuse a same-name create while the old one is still in
  # DELETING; wait for it to be fully gone (5m timeout, endpoints can be slow).
  wait_resource_deleted 'ai endpoint' "$EXISTING_ID" 5 || {
    echo "  ✗ Old endpoint never finished deleting; aborting." >&2
    exit 1
  }
  # fall through to create
elif [[ "$HAS_EXISTING" == "1" ]]; then
  echo "  ✓ Reusing existing endpoint: $EXISTING_ID"
  JSON="$(nebius ai endpoint get "$EXISTING_ID" --format json)"
  STATE="$(echo "$JSON" | json_get '.status.state')"
  PUBLIC_ENDPOINT="$(echo "$JSON" | json_get '.status.public_endpoints[0] // ""')"
  EXISTING_TOKEN="$(echo "$JSON" | json_get '.spec.auth_token // ""')"
  echo "    state=$STATE"
  echo "    public_endpoint=$PUBLIC_ENDPOINT"
  save_env ENDPOINT_ID "$EXISTING_ID"
  if [[ -n "$EXISTING_TOKEN" ]]; then
    save_env AUTH_TOKEN "$EXISTING_TOKEN"
  fi
  if [[ -n "$PUBLIC_ENDPOINT" ]]; then
    save_env ENDPOINT_PUBLIC_ENDPOINT "$PUBLIC_ENDPOINT"
  fi
  echo ""
  echo "    Re-run with --force (or FORCE=1) to delete and create a fresh endpoint."
  echo "Next: bash scripts/6_test_endpoint.sh"
  exit 0
fi

# Generate a fresh bearer token; vLLM accepts it as `Authorization: Bearer ...`.
AUTH_TOKEN="$(openssl rand -hex 32)"
LORA_PATH="$BUCKET_MOUNT_PATH/$TRAIN_OUTPUT_PREFIX/$RUN_ID/$ENDPOINT_CHECKPOINT"

cat <<EOF
── Creating endpoint with: ────────────────────────────
  PROJECT_ID=$PROJECT_ID
  SUBNET_ID=$SUBNET_ID
  BUCKET_ID=$BUCKET_ID
  BUCKET_MOUNT_PATH=$BUCKET_MOUNT_PATH
  RUN_ID=$RUN_ID
  LORA_PATH=$LORA_PATH
  MODEL=$ENDPOINT_MODEL (served as: $ENDPOINT_LORA_NAME)
EOF

JSON=""
if ! nebius_capture_json JSON \
    ai endpoint create \
    --parent-id "$PROJECT_ID" \
    --name "$ENDPOINT_NAME" \
    --image "$ENDPOINT_IMAGE" \
    --container-command "python3 -m vllm.entrypoints.openai.api_server" \
    --args "--model $ENDPOINT_MODEL --enable-lora --lora-modules $ENDPOINT_LORA_NAME=$LORA_PATH --enable-auto-tool-choice --tool-call-parser hermes --host 0.0.0.0 --port $ENDPOINT_PORT" \
    --platform "$ENDPOINT_PLATFORM" \
    --preset "$ENDPOINT_PRESET" \
    --public \
    --container-port "$ENDPOINT_PORT" \
    --auth token \
    --token "$AUTH_TOKEN" \
    --shm-size 16Gi \
    --volume "$BUCKET_ID:$BUCKET_MOUNT_PATH:ro" \
    --subnet-id "$SUBNET_ID" \
    --preemptible \
    --format json; then
  echo "" >&2
  echo "  The endpoint may have been created server-side anyway." >&2
  echo "  Re-run this script — it will look up the endpoint by name and reuse it:" >&2
  echo "    bash scripts/5_create_endpoint.sh" >&2
  exit 1
fi

ENDPOINT_ID="$(echo "$JSON" | json_get '.metadata.id')"
STATE="$(echo "$JSON" | json_get '.status.state // "UNKNOWN"')"
PUBLIC_ENDPOINT="$(echo "$JSON" | json_get '.status.public_endpoints[0] // ""')"

echo "  ✓ Endpoint created: $ENDPOINT_ID (state=$STATE)"
save_env ENDPOINT_ID "$ENDPOINT_ID"
save_env AUTH_TOKEN "$AUTH_TOKEN"
if [[ -n "$PUBLIC_ENDPOINT" ]]; then
  save_env ENDPOINT_PUBLIC_ENDPOINT "$PUBLIC_ENDPOINT"
fi

echo ""
echo "Next: bash scripts/6_test_endpoint.sh"
