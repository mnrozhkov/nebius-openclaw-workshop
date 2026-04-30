#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

step_header 2 "Bootstrap object storage and upload training files"

load_env
require_cmd nebius
require_cmd aws
require_cmd jq

PROJECT_ID="$(resolve_project_id)"

# ── Bucket name (auto-generated if not pinned) ──────────────
# Re-runs on the same project never collide because we add a random suffix.
if [[ -z "${BUCKET_NAME:-}" || "${BUCKET_NAME:-}" == "workshop-llm" ]]; then
  RAND_SUFFIX="$(openssl rand -hex 3)"
  BUCKET_NAME="workshop-llm-${RAND_SUFFIX}"
  echo "  ℹ  Auto-generated bucket name: $BUCKET_NAME"
  save_env BUCKET_NAME "$BUCKET_NAME"
fi

# ── Register bucket in Nebius control plane ─────────────────
# Must use nebius CLI here — `aws s3 mb` only hits the S3 API and won't
# show in the Nebius console or be mountable into training jobs/endpoints.
echo ""
echo "── Setting up object storage ──────────────────────────"
if resolve_resource_id 'storage bucket' BUCKET_ID BUCKET_ID BUCKET_NAME; then
  echo "  ✓ Bucket already exists: $BUCKET_NAME ($BUCKET_ID)"
else
  echo "  Creating bucket: $BUCKET_NAME"
  nebius storage bucket create \
    --name "$BUCKET_NAME" \
    --parent-id "$PROJECT_ID"
  resolve_resource_id 'storage bucket' BUCKET_ID BUCKET_ID BUCKET_NAME
  echo "  ✓ Bucket created: $BUCKET_NAME ($BUCKET_ID)"
fi
save_env BUCKET_ID "$BUCKET_ID"

# ── Create service account + access key ─────────────────────
SA_NAME="object-storage-sa-workshop"
TENANT_ID="$(nebius iam project get "$PROJECT_ID" --format json | json_get '.metadata.parent_id')"
# `editors` is a Nebius built-in group, exactly one per tenant — keep the
# direct get-by-name lookup here.
EDITORS_GROUP_ID="$(nebius iam group get-by-name --name editors --parent-id "$TENANT_ID" --format json | json_get '.metadata.id')"

# We don't track the SA id in .env, so pass "-" as the ID-var slot.
if resolve_resource_id 'iam service-account' SA_ID - SA_NAME; then
  echo "  ✓ Service account exists: $SA_ID"
else
  echo "  Creating service account: $SA_NAME"
  SA_ID="$(nebius iam service-account create \
    --name "$SA_NAME" \
    --parent-id "$PROJECT_ID" \
    --format jsonpath='{.metadata.id}')"
  nebius iam group-membership create \
    --parent-id "$EDITORS_GROUP_ID" \
    --member-id "$SA_ID" >/dev/null
  echo "  ✓ Service account created: $SA_ID"
fi

# Use v2 API: the older `nebius iam access-key create` returns the secret as
# a plain string, not JSON, so jq can't parse it.
echo "  Creating access key..."
ACCESS_KEY_JSON="$(nebius iam v2 access-key create \
  --account-service-account-id "$SA_ID" \
  --description 'AWS CLI workshop' \
  --format json)"

AWS_KEY_ID="$(echo "$ACCESS_KEY_JSON"   | jq -r '.status.aws_access_key_id')"
AWS_KEY_SECRET="$(echo "$ACCESS_KEY_JSON" | jq -r '.status.secret')"
echo "  ✓ Access key created"

# ── Configure AWS CLI ───────────────────────────────────────
# Do NOT use `aws configure set endpoint_url` — that causes a
# 'str has no attribute get' parse error in some aws-cli versions.
# Pass --endpoint-url "$S3_ENDPOINT" explicitly on every call instead.
aws configure set aws_access_key_id     "$AWS_KEY_ID"
aws configure set aws_secret_access_key "$AWS_KEY_SECRET"
aws configure set region "${NEBIUS_REGION:-eu-north1}"
echo "  ✓ AWS CLI configured for Nebius S3 (region: ${NEBIUS_REGION:-eu-north1})"

# ── Upload training files ───────────────────────────────────
echo ""
echo "── Uploading training files ───────────────────────────"

upload_if_present() {
  local obj="$1"
  for search_path in "$ROOT_DIR" "$ROOT_DIR/.."; do
    if [[ -f "$search_path/$obj" ]]; then
      aws s3 cp "$search_path/$obj" \
        "s3://$BUCKET_NAME/$obj" \
        --endpoint-url "$S3_ENDPOINT"
      echo "  ✓ Uploaded $obj"
      return 0
    fi
  done
  echo "  ✗ Could not find $obj in $ROOT_DIR or its parent."
  return 1
}

upload_if_present "$TRAIN_CONFIG_OBJECT"
upload_if_present "$TRAIN_DATA_OBJECT"

# ── Verify ──────────────────────────────────────────────────
echo ""
echo "── Bucket contents ────────────────────────────────────"
aws s3 ls "s3://$BUCKET_NAME/" --endpoint-url "$S3_ENDPOINT"

echo ""
echo "  ✓ Storage bootstrap done"
echo "    project_id=$PROJECT_ID"
echo "    bucket=$BUCKET_NAME ($BUCKET_ID)"
echo "    service_account_id=$SA_ID"
echo ""
echo "Next: bash scripts/3_submit_finetune.sh"
