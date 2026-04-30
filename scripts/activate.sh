# Source this file in any new terminal to load the workshop env vars:
#   source scripts/activate.sh
#
# Required when you want to run manual `nebius ai ...` / `curl` / `aws s3`
# commands in a fresh terminal -- the numbered scripts (1_*..8_*) load .env
# themselves and do not need this.

# Resolve repo root from the location of this file.
# - bash: BASH_SOURCE[0]
# - zsh:  ${(%):-%N} (path of sourced file)
# - fallback: $0
__WORKSHOP_SOURCE="${BASH_SOURCE[0]:-}"
if [[ -z "${__WORKSHOP_SOURCE}" && -n "${ZSH_VERSION:-}" ]]; then
  __WORKSHOP_SOURCE="${(%):-%N}"
fi
__WORKSHOP_SOURCE="${__WORKSHOP_SOURCE:-$0}"
__WORKSHOP_ROOT="$(cd "$(dirname "${__WORKSHOP_SOURCE}")/.." && pwd)"
__WORKSHOP_ENV="${WORKSHOP_ENV_FILE:-${__WORKSHOP_ROOT}/.env}"

if [[ ! -f "${__WORKSHOP_ENV}" ]]; then
  echo "Missing env file: ${__WORKSHOP_ENV}"
  echo "Copy .env.example to .env and fill required values, then re-source this file."
  unset __WORKSHOP_ROOT __WORKSHOP_ENV
  return 1 2>/dev/null || exit 1
fi

set -a
# shellcheck source=/dev/null
source "${__WORKSHOP_ENV}"
set +a

echo "Workshop env loaded from ${__WORKSHOP_ENV}"
echo "Key values:"
echo "  PROJECT_ID=${PROJECT_ID:-<not set>}"
echo "  SUBNET_ID=${SUBNET_ID:-<not set>}"
echo "  BUCKET_NAME=${BUCKET_NAME:-<not set>}"
echo "  RUN_ID=${RUN_ID:-<not set>}"
echo "  ENDPOINT_PUBLIC_ENDPOINT=${ENDPOINT_PUBLIC_ENDPOINT:-<not set>}"
echo "  AUTH_TOKEN=${AUTH_TOKEN:+<set>}${AUTH_TOKEN:-<not set>}"
echo "  OPENCLAW_PUBLIC_ENDPOINT=${OPENCLAW_PUBLIC_ENDPOINT:-<not set>}"
echo "  OPENCLAW_GATEWAY_TOKEN=${OPENCLAW_GATEWAY_TOKEN:+<set>}${OPENCLAW_GATEWAY_TOKEN:-<not set>}"

unset __WORKSHOP_ROOT __WORKSHOP_ENV
