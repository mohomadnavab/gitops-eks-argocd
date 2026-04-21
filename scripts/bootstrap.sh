#!/usr/bin/env bash
# =============================================================================
# bootstrap.sh
#
# Creates the AWS infrastructure required BEFORE Terraform can run:
#   1. S3 bucket  — stores terraform.tfstate (encrypted, versioned)
#   2. DynamoDB table — provides state-locking (prevents concurrent apply)
#
# This script is IDEMPOTENT: safe to run multiple times.
# It is called automatically by deploy.sh — no need to run it manually.
#
# Usage:
#   ./scripts/bootstrap.sh [--config <path>]
#
# Arguments:
#   --config   Path to config.env  [default: ./config.env]
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

# ── Argument parsing ──────────────────────────────────────────────────────────
CONFIG_FILE="${ROOT_DIR}/config.env"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--config <path>]"
      exit 0
      ;;
    *) echo "ERROR: Unknown argument: $1" >&2; exit 1 ;;
  esac
done

# ── Load config ───────────────────────────────────────────────────────────────
if [[ ! -f "${CONFIG_FILE}" ]]; then
  echo "ERROR: Config file not found: ${CONFIG_FILE}"
  echo "       Run: cp config.env.example config.env && edit config.env"
  exit 1
fi

# shellcheck source=/dev/null
source "${CONFIG_FILE}"

# ── Validate required variables ───────────────────────────────────────────────
REQUIRED_VARS=(AWS_REGION PROJECT_NAME)
for var in "${REQUIRED_VARS[@]}"; do
  if [[ -z "${!var:-}" ]]; then
    echo "ERROR: Required variable '${var}' is not set in ${CONFIG_FILE}" >&2
    exit 1
  fi
done

# ── Derive backend resource names ─────────────────────────────────────────────
AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" || {
  echo "ERROR: Failed to get AWS Account ID. Check your AWS credentials." >&2
  exit 1
}

TF_STATE_BUCKET="${PROJECT_NAME}-tf-state-${AWS_ACCOUNT_ID}"
TF_LOCK_TABLE="${PROJECT_NAME}-tf-locks"

echo ""
echo "╔══════════════════════════════════════════════════════╗"
echo "║         Bootstrap: Terraform Remote State            ║"
echo "╚══════════════════════════════════════════════════════╝"
echo "  AWS Account : ${AWS_ACCOUNT_ID}"
echo "  AWS Region  : ${AWS_REGION}"
echo "  S3 Bucket   : ${TF_STATE_BUCKET}"
echo "  DynamoDB    : ${TF_LOCK_TABLE}"
echo ""

# ── S3 Bucket ─────────────────────────────────────────────────────────────────
echo "▶ Creating S3 bucket for Terraform state..."

if aws s3api head-bucket --bucket "${TF_STATE_BUCKET}" --region "${AWS_REGION}" 2>/dev/null; then
  echo "  ✓ S3 bucket already exists: ${TF_STATE_BUCKET}"
else
  if [[ "${AWS_REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket \
      --bucket "${TF_STATE_BUCKET}" \
      --region "${AWS_REGION}" \
      --output text >/dev/null
  else
    aws s3api create-bucket \
      --bucket "${TF_STATE_BUCKET}" \
      --region "${AWS_REGION}" \
      --create-bucket-configuration LocationConstraint="${AWS_REGION}" \
      --output text >/dev/null
  fi
  echo "  ✓ S3 bucket created: ${TF_STATE_BUCKET}"
fi

# Enable versioning (allows state history and recovery)
aws s3api put-bucket-versioning \
  --bucket "${TF_STATE_BUCKET}" \
  --versioning-configuration Status=Enabled \
  --region "${AWS_REGION}"
echo "  ✓ Versioning enabled"

# Enable server-side encryption
aws s3api put-bucket-encryption \
  --bucket "${TF_STATE_BUCKET}" \
  --server-side-encryption-configuration '{
    "Rules": [{
      "ApplyServerSideEncryptionByDefault": {
        "SSEAlgorithm": "AES256"
      }
    }]
  }' \
  --region "${AWS_REGION}"
echo "  ✓ Server-side encryption enabled"

# Block all public access
aws s3api put-public-access-block \
  --bucket "${TF_STATE_BUCKET}" \
  --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true \
  --region "${AWS_REGION}"
echo "  ✓ Public access blocked"

# ── DynamoDB Table ────────────────────────────────────────────────────────────
echo ""
echo "▶ Creating DynamoDB table for state locking..."

if aws dynamodb describe-table \
    --table-name "${TF_LOCK_TABLE}" \
    --region "${AWS_REGION}" \
    --output text >/dev/null 2>&1; then
  echo "  ✓ DynamoDB table already exists: ${TF_LOCK_TABLE}"
else
  aws dynamodb create-table \
    --table-name "${TF_LOCK_TABLE}" \
    --attribute-definitions AttributeName=LockID,AttributeType=S \
    --key-schema AttributeName=LockID,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST \
    --region "${AWS_REGION}" \
    --output text >/dev/null

  echo "  ✓ DynamoDB table created: ${TF_LOCK_TABLE}"

  # Wait until table is active
  echo "  ⏳ Waiting for table to become ACTIVE..."
  aws dynamodb wait table-exists \
    --table-name "${TF_LOCK_TABLE}" \
    --region "${AWS_REGION}"
  echo "  ✓ DynamoDB table is ACTIVE"
fi

# ── Export for use by deploy.sh ───────────────────────────────────────────────
# Write the derived values back so deploy.sh can pick them up
cat > "${ROOT_DIR}/.bootstrap.env" <<EOF
TF_STATE_BUCKET=${TF_STATE_BUCKET}
TF_LOCK_TABLE=${TF_LOCK_TABLE}
AWS_ACCOUNT_ID=${AWS_ACCOUNT_ID}
EOF

echo ""
echo "✅ Bootstrap complete."
echo "   State bucket : s3://${TF_STATE_BUCKET}"
echo "   Lock table   : ${TF_LOCK_TABLE}"
echo ""
