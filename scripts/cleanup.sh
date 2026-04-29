#!/usr/bin/env bash
# Tear down all Nebius resources created by this workshop.
# Reads IDs from .env. Each deletion is best-effort: missing IDs are skipped.
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

step_header 0 "Cleanup -- delete workshop resources"

load_env
require_cmd nebius
require_cmd jq

PROJECT_ID="$(resolve_project_id)"

confirm() {
  local prompt="$1"
  if [[ "${ASSUME_YES:-}" == "1" ]]; then
    return 0
  fi
  read -r -p "$prompt [y/N] " ans
  [[ "$ans" == "y" || "$ans" == "Y" ]]
}

delete_endpoint_if_exists() {
  local id_var="$1"
  local name_var="$2"
  local label="$3"
  local id=""
  # ID-first; falls back to name lookup. resolve_resource_id will exit 1
  # on duplicate names — safer than silently picking one for a destructive op.
  resolve_resource_id 'ai endpoint' id "$id_var" "$name_var" || true
  if [[ -z "$id" ]]; then
    echo "  • ${label}: nothing to delete"
    return
  fi
  if confirm "Delete ${label} endpoint ${id}?"; then
    nebius ai endpoint delete "$id" || true
    echo "  ✓ Deleted ${label} endpoint ${id}"
  else
    echo "  • Skipped ${label} endpoint ${id}"
  fi
}

delete_job_if_exists() {
  local id=""
  resolve_resource_id 'ai job' id JOB_ID TRAIN_JOB_NAME || true
  if [[ -z "$id" ]]; then
    echo "  • Training job: nothing to delete"
    return
  fi
  if confirm "Delete training job ${id}?"; then
    nebius ai job delete "$id" || true
    echo "  ✓ Deleted training job ${id}"
  else
    echo "  • Skipped training job ${id}"
  fi
}

delete_bucket_if_exists() {
  local name="${BUCKET_NAME:-}"
  if [[ -z "$name" ]]; then
    echo "  • Bucket: nothing to delete"
    return
  fi
  local id=""
  resolve_resource_id 'storage bucket' id BUCKET_ID BUCKET_NAME || true
  if [[ -z "$id" ]]; then
    echo "  • Bucket ${name}: not found, nothing to delete"
    return
  fi
  if ! confirm "Empty + delete bucket ${name} (${id})?"; then
    echo "  • Skipped bucket ${name}"
    return
  fi
  if command -v aws >/dev/null 2>&1; then
    echo "  Emptying bucket ${name}..."
    aws s3 rm "s3://${name}" --recursive --endpoint-url "$S3_ENDPOINT" || true
  fi
  nebius storage bucket delete --id "$id" || true
  echo "  ✓ Deleted bucket ${name}"
}

delete_service_account() {
  local sa_name="object-storage-sa-workshop"
  local sa_id=""
  # No .env-tracked ID for the SA; pass "-" so the helper goes straight to
  # name lookup (still safe — duplicates will be flagged via exit 1).
  # Bash dynamic scoping makes the local `sa_name` visible inside the helper.
  resolve_resource_id 'iam service-account' sa_id - sa_name || true
  if [[ -z "$sa_id" ]]; then
    echo "  • Service account: nothing to delete"
    return
  fi
  if confirm "Delete service account ${sa_name} (${sa_id})?"; then
    nebius iam service-account delete "$sa_id" || true
    echo "  ✓ Deleted service account ${sa_id}"
  else
    echo "  • Skipped service account ${sa_id}"
  fi
}

echo "This will delete workshop endpoints, the training job, the bucket, and the service account."
echo "Use ASSUME_YES=1 bash scripts/cleanup.sh to skip individual confirmations."
echo ""

delete_endpoint_if_exists OPENCLAW_ENDPOINT_ID OPENCLAW_ENDPOINT_NAME "OpenClaw"
delete_endpoint_if_exists ENDPOINT_ID         ENDPOINT_NAME         "LLM"
delete_job_if_exists
delete_bucket_if_exists
delete_service_account

echo ""
echo "  ✓ Cleanup pass complete."
echo "    Note: .env still holds previous IDs/tokens. Wipe those keys manually if you intend to start over."
