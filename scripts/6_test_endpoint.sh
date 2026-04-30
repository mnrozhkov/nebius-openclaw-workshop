#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

step_header 6 "Wait for endpoint RUNNING and run a sample inference"

load_env
require_cmd nebius
require_cmd jq
require_cmd curl

: "${ENDPOINT_NAME:?ENDPOINT_NAME is required}"
: "${ENDPOINT_LORA_NAME:?ENDPOINT_LORA_NAME is required}"

PROJECT_ID="$(resolve_project_id)"

# Resolve ENDPOINT_ID from positional arg, env, or by name.
ENDPOINT_ID="${1:-${ENDPOINT_ID:-}}"
if [[ -z "$ENDPOINT_ID" ]]; then
  if ! resolve_resource_id 'ai endpoint' ENDPOINT_ID ENDPOINT_ID ENDPOINT_NAME; then
    echo "  ✗ No endpoint named '$ENDPOINT_NAME' found. Run 5_create_endpoint.sh first." >&2
    exit 1
  fi
  save_env ENDPOINT_ID "$ENDPOINT_ID"
fi

# Resolve AUTH_TOKEN from positional arg, env, or by reading endpoint spec.
AUTH_TOKEN="${2:-${AUTH_TOKEN:-}}"
if [[ -z "$AUTH_TOKEN" ]]; then
  AUTH_TOKEN="$(nebius ai endpoint get "$ENDPOINT_ID" --format json | json_get '.spec.auth_token // ""')"
  if [[ -n "$AUTH_TOKEN" ]]; then
    save_env AUTH_TOKEN "$AUTH_TOKEN"
  fi
fi

if [[ -z "$AUTH_TOKEN" ]]; then
  echo "  ✗ Could not resolve AUTH_TOKEN. Re-run 5_create_endpoint.sh."
  exit 1
fi

JSON="$(wait_endpoint_running "$ENDPOINT_ID" 15)"
PUBLIC_ENDPOINT="$(echo "$JSON" | json_get '.status.public_endpoints[0] // ""')"
save_env ENDPOINT_PUBLIC_ENDPOINT "$PUBLIC_ENDPOINT"

echo ""
echo "── Sample inferences (3 tickets from support_tickets.csv) ─"
echo "  POST http://$PUBLIC_ENDPOINT/v1/chat/completions"
echo "  (vLLM may need ~1-2 min after RUNNING to load the LoRA adapter;"
echo "   the first call retries; subsequent calls hit a warm model)"

# vLLM endpoints frequently flip to RUNNING before the model+LoRA are loaded;
# in that window the gateway can return non-JSON (HTML/plain "warming up"
# bodies) which used to crash a naive `curl | jq` pipeline with a cryptic
# "Invalid numeric literal" error. http_post_json_retry handles warmup.
for i in "${!WORKSHOP_SMOKE_PROMPTS[@]}"; do
  q="${WORKSHOP_SMOKE_PROMPTS[$i]}"
  echo ""
  echo "  [$((i+1))/${#WORKSHOP_SMOKE_PROMPTS[@]}] Q: $q"

  # Build payload with jq so quotes/specials in $q can never break the JSON.
  PAYLOAD="$(jq -n --arg model "$ENDPOINT_LORA_NAME" --arg q "$q" \
    '{model:$model, messages:[{role:"user", content:$q}]}')"

  RESPONSE=""
  if ! http_post_json_retry RESPONSE \
      "http://$PUBLIC_ENDPOINT/v1/chat/completions" \
      "Authorization: Bearer $AUTH_TOKEN" \
      "$PAYLOAD"; then
    echo ""
    echo "  ✗ Endpoint did not return valid JSON for prompt $((i+1))."
    echo "    Inspect logs:  nebius ai endpoint get $ENDPOINT_ID --format json"
    exit 1
  fi

  ANSWER="$(echo "$RESPONSE" | jq -r '.choices[0].message.content // .')"
  TRUNCATED="$(printf '%s' "$ANSWER" | head -c 240)"
  if (( ${#ANSWER} > 240 )); then TRUNCATED="${TRUNCATED}..."; fi
  echo "      A: $TRUNCATED"
done

echo ""
echo "  ✓ Endpoint is responding (3/3 prompts answered)."
echo ""
echo "Next: bash scripts/7_deploy_openclaw.sh"
