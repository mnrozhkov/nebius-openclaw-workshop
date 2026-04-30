#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

step_header 7 "Deploy OpenClaw as a serverless CPU endpoint"

load_env
require_cmd nebius
require_cmd jq
require_cmd curl
require_cmd openssl
require_cmd base64

: "${OPENCLAW_ENDPOINT_NAME:?OPENCLAW_ENDPOINT_NAME is required}"
: "${OPENCLAW_PORT:?OPENCLAW_PORT is required}"
: "${OPENCLAW_PLATFORM:?OPENCLAW_PLATFORM is required}"
: "${OPENCLAW_PRESET:?OPENCLAW_PRESET is required}"
: "${OPENCLAW_IMAGE:?OPENCLAW_IMAGE is required}"
: "${ENDPOINT_PUBLIC_ENDPOINT:?ENDPOINT_PUBLIC_ENDPOINT is required (run 6_test_endpoint.sh first)}"
: "${AUTH_TOKEN:?AUTH_TOKEN is required (run 5_create_endpoint.sh first)}"

PROJECT_ID="$(resolve_project_id)"
SUBNET_ID="$(resolve_subnet_id)"

FORCE_MODE=0
if is_force_mode "$@"; then
  FORCE_MODE=1
  echo "  --force: existing OpenClaw endpoint (if any) will be deleted before re-creating"
fi

# Idempotent reuse: if the OpenClaw endpoint already exists, fetch its state
# and skip recreation. Token cannot be recovered from the API, so we only
# reuse if OPENCLAW_GATEWAY_TOKEN is already saved in .env.
EXISTING_ID=""
HAS_EXISTING=0
if resolve_resource_id 'ai endpoint' EXISTING_ID OPENCLAW_ENDPOINT_ID OPENCLAW_ENDPOINT_NAME; then
  HAS_EXISTING=1
fi

if [[ "$HAS_EXISTING" -eq 1 && "$FORCE_MODE" == "1" ]]; then
  echo ""
  echo "  --force: deleting existing OpenClaw endpoint $EXISTING_ID before re-creating"
  nebius ai endpoint delete "$EXISTING_ID" || true
  save_env OPENCLAW_ENDPOINT_ID ""
  save_env OPENCLAW_PUBLIC_ENDPOINT ""
  # The token baked into the deleted endpoint is gone; we'll regenerate below.
  save_env OPENCLAW_GATEWAY_TOKEN ""
  OPENCLAW_GATEWAY_TOKEN=""
  wait_resource_deleted 'ai endpoint' "$EXISTING_ID" 5 || {
    echo "  ✗ Old endpoint never finished deleting; aborting." >&2
    exit 1
  }
  HAS_EXISTING=0
  # fall through to create
fi

if [[ "$HAS_EXISTING" -eq 1 && -n "${OPENCLAW_GATEWAY_TOKEN:-}" ]]; then
  echo "  ✓ Reusing existing OpenClaw endpoint: $EXISTING_ID"
  JSON="$(wait_endpoint_running "$EXISTING_ID" 15)"
  OPENCLAW_PUBLIC_ENDPOINT="$(echo "$JSON" | json_get '.status.public_endpoints[0] // ""')"
  save_env OPENCLAW_ENDPOINT_ID "$EXISTING_ID"
  save_env OPENCLAW_PUBLIC_ENDPOINT "$OPENCLAW_PUBLIC_ENDPOINT"
  echo ""
  echo "  OpenClaw endpoint URL: http://$OPENCLAW_PUBLIC_ENDPOINT"
  echo "  Re-run with --force (or FORCE=1) to delete and create a fresh OpenClaw endpoint."
  echo "Next: bash scripts/8_run_triage.sh"
  exit 0
fi

# If a stale endpoint exists but we lost the token, force the user to clean
# up first (since we cannot reconstruct the token baked into its config).
if [[ "$HAS_EXISTING" -eq 1 && -z "${OPENCLAW_GATEWAY_TOKEN:-}" ]]; then
  echo "  ✗ Endpoint $OPENCLAW_ENDPOINT_NAME already exists ($EXISTING_ID)" >&2
  echo "    but OPENCLAW_GATEWAY_TOKEN is not in .env, so we cannot reuse it." >&2
  echo "    Restore the token in .env, or re-run with --force to delete and re-create:" >&2
  echo "      bash scripts/7_deploy_openclaw.sh --force" >&2
  exit 1
fi

# ── Build OpenClaw config ─────────────────────────────────
OPENCLAW_GATEWAY_TOKEN="$(openssl rand -hex 32)"
save_env OPENCLAW_GATEWAY_TOKEN "$OPENCLAW_GATEWAY_TOKEN"

# Gateway listens on LAN (the public endpoint terminates HTTPS upstream),
# auth is "token" mode using OPENCLAW_GATEWAY_TOKEN, and the only enabled
# provider is your custom LLM endpoint mounted as model "qwen-support".
# The default agent ("openclaw") points at nebius/qwen-support.
OPENCLAW_CONFIG=$(cat <<EOF
{
  "gateway": {
    "mode": "local",
    "bind": "lan",
    "controlUi": {
      "dangerouslyAllowHostHeaderOriginFallback": true,
      "dangerouslyDisableDeviceAuth": true
    },
    "auth": {
      "mode": "token",
      "token": "${OPENCLAW_GATEWAY_TOKEN}"
    },
    "http": {
      "endpoints": {
        "chatCompletions": { "enabled": true }
      }
    }
  },
  "models": {
    "providers": {
      "nebius": {
        "baseUrl": "http://${ENDPOINT_PUBLIC_ENDPOINT}/v1",
        "apiKey": "${AUTH_TOKEN}",
        "api": "openai-completions",
        "models": [
          {
            "id": "qwen-support",
            "name": "qwen-support",
            "api": "openai-completions",
            "maxTokens": 256,
            "contextWindow": 32768
          }
        ]
      }
    }
  },
  "agents": {
    "defaults": {
      "model": {
        "primary": "${OPENCLAW_MODEL:-nebius/qwen-support}"
      }
    }
  }
}
EOF
)

OPENCLAW_CONFIG_B64="$(printf '%s' "$OPENCLAW_CONFIG" | base64 | tr -d '\n')"

# ── Create OpenClaw serverless CPU endpoint ───────────────
cat <<EOF
── Creating OpenClaw endpoint with: ──────────────────
  PROJECT_ID=$PROJECT_ID
  SUBNET_ID=$SUBNET_ID
  OPENCLAW_IMAGE=$OPENCLAW_IMAGE
  OPENCLAW_PLATFORM=$OPENCLAW_PLATFORM
  OPENCLAW_PRESET=$OPENCLAW_PRESET
  upstream LLM=$ENDPOINT_PUBLIC_ENDPOINT
EOF

# Container starts OpenClaw: writes config to /home/node/.openclaw/openclaw.json,
# then runs `node dist/index.js gateway run` on the configured port.
ARGS="-lc 'mkdir -p /home/node/.openclaw && echo ${OPENCLAW_CONFIG_B64} | base64 -d > /home/node/.openclaw/openclaw.json && cd /app && node dist/index.js gateway run --port ${OPENCLAW_PORT} --bind lan --allow-unconfigured'"

JSON=""
if ! nebius_capture_json JSON \
    ai endpoint create \
    --parent-id "$PROJECT_ID" \
    --name "$OPENCLAW_ENDPOINT_NAME" \
    --image "$OPENCLAW_IMAGE" \
    --container-command bash \
    --args "$ARGS" \
    --platform "$OPENCLAW_PLATFORM" \
    --preset "$OPENCLAW_PRESET" \
    --public \
    --container-port "$OPENCLAW_PORT" \
    --subnet-id "$SUBNET_ID" \
    --env "OPENCLAW_GATEWAY_TOKEN=${OPENCLAW_GATEWAY_TOKEN}" \
    --format json; then
  echo "" >&2
  echo "  The OpenClaw endpoint may have been created server-side anyway." >&2
  echo "  Re-run this script — it will look up the endpoint by name and reuse it:" >&2
  echo "    bash scripts/7_deploy_openclaw.sh" >&2
  exit 1
fi

if [[ "${PRINT_CREATE_JSON:-}" == "1" ]]; then
  echo ""
  echo "── OpenClaw create response (json) ────────────────────"
  echo "$JSON" | jq .
fi

OPENCLAW_ENDPOINT_ID="$(echo "$JSON" | json_get '.metadata.id')"
echo "  ✓ OpenClaw endpoint created: $OPENCLAW_ENDPOINT_ID"
save_env OPENCLAW_ENDPOINT_ID "$OPENCLAW_ENDPOINT_ID"

# ── Wait until RUNNING, then save public endpoint ─────────
JSON="$(wait_endpoint_running "$OPENCLAW_ENDPOINT_ID" 15)"
OPENCLAW_PUBLIC_ENDPOINT="$(echo "$JSON" | json_get '.status.public_endpoints[0] // ""')"
save_env OPENCLAW_PUBLIC_ENDPOINT "$OPENCLAW_PUBLIC_ENDPOINT"

# ── Smoke test ────────────────────────────────────────────
echo ""
echo "── Smoke test (3 tickets from support_tickets.csv) ─────"
echo "  POST http://$OPENCLAW_PUBLIC_ENDPOINT/v1/chat/completions"
echo "  (OpenClaw + upstream vLLM may need a few seconds to be ready; we retry)"

for i in "${!WORKSHOP_SMOKE_PROMPTS[@]}"; do
  q="${WORKSHOP_SMOKE_PROMPTS[$i]}"
  echo ""
  echo "  [$((i+1))/${#WORKSHOP_SMOKE_PROMPTS[@]}] Q: $q"

  PAYLOAD="$(jq -n --arg q "$q" \
    '{model:"openclaw", messages:[{role:"user", content:$q}]}')"

  RESPONSE=""
  if ! http_post_json_retry RESPONSE \
      "http://$OPENCLAW_PUBLIC_ENDPOINT/v1/chat/completions" \
      "Authorization: Bearer $OPENCLAW_GATEWAY_TOKEN" \
      "$PAYLOAD"; then
    echo ""
    echo "  ✗ OpenClaw did not return valid JSON for prompt $((i+1))."
    echo "    Inspect logs:  nebius ai endpoint get $OPENCLAW_ENDPOINT_ID --format json"
    exit 1
  fi

  ANSWER="$(echo "$RESPONSE" | jq -r '.choices[0].message.content // .')"
  TRUNCATED="$(printf '%s' "$ANSWER" | head -c 240)"
  if (( ${#ANSWER} > 240 )); then TRUNCATED="${TRUNCATED}..."; fi
  echo "      A: $TRUNCATED"
done

echo ""
echo "  ✓ OpenClaw gateway is responding (3/3 prompts answered)."
echo ""
echo "Next: bash scripts/8_run_triage.sh"
