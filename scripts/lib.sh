#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${WORKSHOP_ENV_FILE:-$ROOT_DIR/.env}"

# Fallback default for the Nebius S3-compatible storage endpoint.
# Region-dependent (eu-north1 here); the real value comes from .env where it
# is documented and editable. This `:-` keeps things working if a user pulled
# a fresh .env.example and forgot to copy S3_ENDPOINT into their .env.
S3_ENDPOINT="${S3_ENDPOINT:-https://storage.eu-north1.nebius.cloud}"

require_env_file() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "Missing env file: $ENV_FILE"
    echo "Copy .env.example to .env and fill required values."
    exit 1
  fi
}

load_env() {
  require_env_file
  set -a
  # shellcheck source=/dev/null
  source "$ENV_FILE"
  set +a
}

# save_env KEY VALUE
# Idempotent update-or-append into $ENV_FILE. Always prints what was saved
# so the user can see exactly which variables changed.
save_env() {
  local key="$1"
  local value="$2"
  require_env_file
  if grep -q "^${key}=" "$ENV_FILE" 2>/dev/null; then
    # Use a delimiter unlikely to appear in tokens/URLs.
    sed -i.bak "s|^${key}=.*|${key}=${value}|" "$ENV_FILE" && rm -f "${ENV_FILE}.bak"
  else
    echo "${key}=${value}" >> "$ENV_FILE"
  fi
  echo "  Saved ${key}=${value} to .env"
}

require_cmd() {
  local c="$1"
  if ! command -v "$c" >/dev/null 2>&1; then
    echo "Missing command: $c"
    exit 1
  fi
}

json_get() {
  jq -r "$1"
}

# Smoke-test prompts shared by step 6 (vLLM direct) and step 7 (OpenClaw
# gateway). Hard-coded copy of the first 3 rows of `support_tickets.csv`
# so all three pipeline stages exercise the same fine-tuned behaviour:
#   - step 6: vLLM endpoint with the LoRA adapter
#   - step 7: OpenClaw routing to vLLM
#   - step 8: Telegram triage over the full CSV (via triage_runner.py)
# If you change support_tickets.csv rows 2-4, mirror the changes here.
WORKSHOP_SMOKE_PROMPTS=(
  "What is the price of the Pro plan?"
  "Do you support Python 3.12?"
  "Can I get SSO on Pro?"
)

# nebius_capture_json OUT_VAR  -- args to nebius (e.g. "ai" "job" "create" ...)
#
# Defensive replacement for `JSON="$(nebius ... --format json)"`.
# Why we need it:
#   - `nebius ai job create --format json` (and similar) sometimes prefixes the
#     JSON object with non-JSON lines (warnings, deprecation notices, progress).
#     Piping that straight into `jq` blows up with cryptic
#     "Invalid numeric literal at line 1, column 4" and the script dies AFTER
#     the resource is created — leaving .env without an ID.
#   - We can't see what nebius wrote because `$(...)` swallows stdout.
#
# This helper:
#   1. Captures stdout and stderr to separate temp files.
#   2. Strips any non-JSON prefix lines (keeps everything from the first
#      `{`/`[` onward).
#   3. Validates the result with `jq -e .` before assigning.
#   4. On failure, prints both streams (capped) for diagnosis and returns 2 so
#      the caller can react (e.g. tell the user to re-run and pick up the
#      already-created resource by name).
#
# Usage:
#   nebius_capture_json JOB_JSON ai job create --parent-id "$PROJECT_ID" ... --format json
nebius_capture_json() {
  local out_var="$1"
  shift
  local stdout_f stderr_f
  stdout_f="$(mktemp)"
  stderr_f="$(mktemp)"
  # Run nebius without `set -e` killing us on its non-zero exit.
  set +e
  nebius "$@" >"$stdout_f" 2>"$stderr_f"
  local rc=$?
  set -e

  if (( rc != 0 )); then
    echo "  ✗ 'nebius $*' failed (exit $rc):" >&2
    head -c 2048 "$stderr_f" >&2
    echo "" >&2
    rm -f "$stdout_f" "$stderr_f"
    return 1
  fi

  local cleaned
  cleaned="$(awk '/^[[:space:]]*[{[]/{p=1} p{print}' "$stdout_f")"

  if [[ -z "$cleaned" ]] || ! printf '%s' "$cleaned" | jq -e . >/dev/null 2>&1; then
    echo "  ✗ Could not parse 'nebius $*' output as JSON." >&2
    echo "    --- stdout (first 1KB) ---" >&2
    head -c 1024 "$stdout_f" >&2
    echo "" >&2
    if [[ -s "$stderr_f" ]]; then
      echo "    --- stderr (first 1KB) ---" >&2
      head -c 1024 "$stderr_f" >&2
      echo "" >&2
    fi

    # Fallback: some CLI versions ignore --format json for create and emit a
    # human-readable summary that still contains the resource ID. Detect ID,
    # then fetch JSON via `nebius ... get --format json`.
    local kind="" id_pattern="" id=""
    if [[ "${1:-}" == "ai" && "${2:-}" == "endpoint" ]]; then
      kind="ai endpoint"
      id_pattern='aiendpoint-[a-z0-9]+'
    elif [[ "${1:-}" == "ai" && "${2:-}" == "job" ]]; then
      kind="ai job"
      id_pattern='aijob-[a-z0-9]+'
    fi

    if [[ -n "$kind" && -n "$id_pattern" ]]; then
      id="$(grep -Eo "$id_pattern" "$stdout_f" | head -n 1 || true)"
      if [[ -n "$id" ]]; then
        local fetched
        fetched="$(nebius ${kind} get "$id" --format json 2>/dev/null || true)"
        if [[ -n "$fetched" ]] && printf '%s' "$fetched" | jq -e . >/dev/null 2>&1; then
          printf -v "$out_var" '%s' "$fetched"
          rm -f "$stdout_f" "$stderr_f"
          echo "    ✓ Parsed via fallback: used ${kind} get $id" >&2
          return 0
        fi
      fi
    fi

    rm -f "$stdout_f" "$stderr_f"
    return 2
  fi

  printf -v "$out_var" '%s' "$cleaned"
  rm -f "$stdout_f" "$stderr_f"
  return 0
}

# resolve_resource_id KIND OUT_VAR ID_VAR NAME_VAR
#
# Hybrid resolver: prefers a known ID, falls back to name lookup, refuses to
# guess on duplicates. Designed to fix the brittleness of `... get-by-name`,
# which fails when more than one resource shares a name (orphaned re-runs,
# multi-user projects, console-created duplicates).
#
# Arguments:
#   KIND      "ai endpoint" | "ai job" | "storage bucket" | "iam service-account"
#             (i.e. the words after `nebius`)
#   OUT_VAR   name of the variable to write the resolved ID into
#   ID_VAR    name of an env variable that may hold a known ID; pass "-" if
#             no .env-tracked ID exists for this resource type
#   NAME_VAR  name of the env variable holding the human-friendly name
#
# Resolution order:
#   1. If $ID_VAR is non-empty AND `nebius KIND get $ID_VAR` succeeds → use it.
#   2. Else list all KIND resources in $PROJECT_ID, filter by name. Then:
#        - exactly 1 match → use it
#        - 0 matches       → return 1 (caller may decide to create)
#        - 2+ matches      → print all candidate IDs and `exit 1`
#
# Output is written via `printf -v` (not stdout) so the helper can `exit 1`
# on ambiguity even when the caller wraps the call inside `$(...)`.
resolve_resource_id() {
  local kind="$1" out_var="$2" id_var="$3" name_var="$4"
  local id_val=""
  local name_val="${!name_var:-}"
  if [[ -n "$id_var" && "$id_var" != "-" ]]; then
    id_val="${!id_var:-}"
  fi

  # 1. ID first
  if [[ -n "$id_val" ]] && nebius ${kind} get "$id_val" --format json >/dev/null 2>&1; then
    printf -v "$out_var" '%s' "$id_val"
    return 0
  fi

  # 2. Name fallback
  if [[ -z "$name_val" ]]; then
    printf -v "$out_var" '%s' ''
    return 1
  fi

  local items
  items="$(nebius ${kind} list --parent-id "$PROJECT_ID" --format json 2>/dev/null \
    | jq -r --arg n "$name_val" '.items[]? | select(.metadata.name == $n) | .metadata.id')"

  local count
  count="$(printf '%s\n' "$items" | grep -c . || true)"

  case "$count" in
    1)
      printf -v "$out_var" '%s' "$items"
      return 0
      ;;
    0)
      printf -v "$out_var" '%s' ''
      return 1
      ;;
    *)
      echo "" >&2
      echo "  ✗ Multiple ${kind} resources named '$name_val' in project ${PROJECT_ID}:" >&2
      printf '      %s\n' $items >&2
      echo "" >&2
      if [[ -n "$id_var" && "$id_var" != "-" ]]; then
        echo "    Pin the one you want by setting ${id_var}=<id> in .env, or delete duplicates." >&2
      else
        echo "    Delete the duplicate(s) and re-run." >&2
      fi
      exit 1
      ;;
  esac
}

# http_post_json_retry OUT_VAR URL AUTH_HEADER BODY [max_attempts] [sleep_seconds]
#
# POST a JSON body and capture the parsed response into OUT_VAR. Handles the
# "endpoint reports RUNNING but the model is still warming up" case that
# repeatedly bit us with cryptic `jq: parse error` crashes:
#   - non-2xx HTTP status → retry
#   - 2xx but body isn't valid JSON → retry
#   - on final failure: print HTTP status + truncated body so the failure is
#     debuggable without re-running with bash -x.
#
# Defaults: 8 attempts × 15s sleep ≈ 2 minutes of warmup tolerance.
http_post_json_retry() {
  local out_var="$1" url="$2" auth_header="$3" body="$4"
  local max_attempts="${5:-8}" sleep_s="${6:-15}"
  local attempt=1 status="" out_f
  out_f="$(mktemp)"

  while (( attempt <= max_attempts )); do
    set +e
    status="$(curl -sS -o "$out_f" -w '%{http_code}' \
      "$url" \
      -H 'Content-Type: application/json' \
      -H "$auth_header" \
      -d "$body")"
    local rc=$?
    set -e

    if (( rc == 0 )) && [[ "$status" =~ ^2[0-9][0-9]$ ]] \
       && jq -e . <"$out_f" >/dev/null 2>&1; then
      printf -v "$out_var" '%s' "$(cat "$out_f")"
      rm -f "$out_f"
      return 0
    fi

    if (( attempt < max_attempts )); then
      local why
      if (( rc != 0 )); then
        why="curl exit ${rc}"
      elif ! [[ "$status" =~ ^2 ]]; then
        why="HTTP ${status}"
      else
        why="HTTP ${status}, body not JSON (likely warming up)"
      fi
      echo "  Attempt ${attempt}/${max_attempts}: ${why} — retrying in ${sleep_s}s..." >&2
    fi
    attempt=$((attempt + 1))
    (( attempt <= max_attempts )) && sleep "$sleep_s"
  done

  echo "  ✗ All ${max_attempts} attempts failed. Last HTTP status: ${status:-<no response>}" >&2
  echo "    --- response body (first 1KB) ---" >&2
  head -c 1024 "$out_f" >&2
  echo "" >&2
  rm -f "$out_f"
  return 1
}

# step_header STEP_NUM DESCRIPTION
# Print a clear "Step N/8: Description" banner.
step_header() {
  local num="$1"
  local desc="$2"
  echo ""
  echo "================================================================"
  echo "  Step ${num}/8: ${desc}"
  echo "================================================================"
}

# is_force_mode "$@"
# Returns 0 if `--force` / `-f` is passed in args, or FORCE=1 in env.
# Used by create scripts to skip the "reuse existing resource" branch.
is_force_mode() {
  [[ "${FORCE:-}" == "1" ]] && return 0
  local a
  for a in "$@"; do
    [[ "$a" == "--force" || "$a" == "-f" ]] && return 0
  done
  return 1
}

# wait_resource_deleted KIND ID [timeout_minutes]
# Polls `nebius KIND get ID` until it returns not-found. Used after a delete
# call before re-creating with the same name (some resource types refuse a
# create while a same-named resource is still in DELETING state).
# Default timeout: 3 minutes.
wait_resource_deleted() {
  local kind="$1" id="$2" timeout_min="${3:-3}"
  local timeout_sec=$((timeout_min * 60)) elapsed=0
  while (( elapsed < timeout_sec )); do
    if ! nebius ${kind} get "$id" --format json >/dev/null 2>&1; then
      return 0
    fi
    echo "  Waiting for ${kind} ${id} to finish deleting... (${elapsed}s / ${timeout_min}m)" >&2
    sleep 5
    elapsed=$((elapsed + 5))
  done
  echo "  ✗ ${kind} ${id} did not finish deleting within ${timeout_min}m" >&2
  return 1
}

# wait_endpoint_running ENDPOINT_ID [timeout_minutes]
# Poll `nebius ai endpoint get` until state=RUNNING and a public endpoint is
# available. Prints state and elapsed time on each poll. Echoes the final
# JSON to stdout on success; returns non-zero on timeout.
# Default timeout: 15 minutes.
wait_endpoint_running() {
  local endpoint_id="$1"
  local timeout_min="${2:-15}"
  local timeout_sec=$((timeout_min * 60))
  local poll_interval=10
  local elapsed=0
  local json="" state="" public_endpoint=""

  while (( elapsed < timeout_sec )); do
    json="$(nebius ai endpoint get "$endpoint_id" --format json 2>/dev/null || true)"
    if [[ -n "$json" ]]; then
      state="$(echo "$json" | jq -r '.status.state // ""')"
      public_endpoint="$(echo "$json" | jq -r '.status.public_endpoints[0] // ""')"
    fi
    echo "  Waiting for endpoint ${endpoint_id}... state=${state:-UNKNOWN} (${elapsed}s / ${timeout_min}m timeout)" >&2
    if [[ "$state" == "RUNNING" && -n "$public_endpoint" ]]; then
      echo "$json"
      return 0
    fi
    sleep "$poll_interval"
    elapsed=$((elapsed + poll_interval))
  done

  echo "  Timeout: endpoint ${endpoint_id} did not reach RUNNING within ${timeout_min}m." >&2
  return 1
}

resolve_project_id() {
  local from_env="${PROJECT_ID:-}"
  if [[ -n "$from_env" && "$from_env" != "project-xxxxxxxxxxxxxxxx" ]]; then
    echo "$from_env"
    return 0
  fi

  local from_cli
  from_cli="$(nebius config get parent-id 2>/dev/null || true)"
  if [[ -n "$from_cli" ]]; then
    echo "$from_cli"
    return 0
  fi

  echo "Unable to resolve project id." >&2
  echo "Set PROJECT_ID in .env or run:" >&2
  echo "  nebius profile create" >&2
  echo "  nebius config set parent-id <project_id>   # parent-id here is your project id" >&2
  return 1
}

resolve_subnet_id() {
  # Scope all subnet lookups to PROJECT_ID. Without --parent-id, the Nebius
  # CLI silently uses its default profile's parent-id, which can be a
  # DIFFERENT project than the one in .env — a common source of
  # "wrong subnet picked up" bugs.
  local parent_id="${PROJECT_ID:-}"
  if [[ -z "$parent_id" ]]; then
    parent_id="$(nebius config get parent-id 2>/dev/null || true)"
  fi
  if [[ -z "$parent_id" ]]; then
    echo "Cannot resolve subnet: PROJECT_ID is empty and 'nebius config get parent-id' returned nothing." >&2
    return 1
  fi

  local from_env="${SUBNET_ID:-}"
  if [[ -n "$from_env" && "$from_env" != "subnet-xxxxxxxxxxxxxxxx" ]]; then
    # Verify the pinned subnet actually belongs to the configured project.
    # Catches stale .env values copied from another project's run.
    local actual_parent
    actual_parent="$(nebius vpc subnet get "$from_env" --format json 2>/dev/null | jq -r '.metadata.parent_id // ""' || true)"
    if [[ -n "$actual_parent" && "$actual_parent" != "$parent_id" ]]; then
      echo "  ✗ SUBNET_ID=$from_env belongs to project $actual_parent, but PROJECT_ID=$parent_id" >&2
      echo "    Remove SUBNET_ID from .env to auto-pick a subnet from the correct project," >&2
      echo "    or set SUBNET_ID to a subnet that lives in $parent_id." >&2
      return 1
    fi
    echo "$from_env"
    return 0
  fi

  local from_cli
  from_cli="$(nebius vpc subnet list --parent-id "$parent_id" --format json 2>/dev/null | jq -r '.items[0].metadata.id // ""' || true)"
  if [[ -n "$from_cli" ]]; then
    echo "$from_cli"
    return 0
  fi

  echo "Unable to resolve subnet id in project ${parent_id}." >&2
  echo "Set SUBNET_ID in .env or create a subnet in Nebius." >&2
  return 1
}
