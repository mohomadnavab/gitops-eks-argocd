#!/usr/bin/env bash
# =============================================================================
# teardown.sh
#
# Destroys ALL resources in correct order:
#   1. ArgoCD Application   (triggers cascade delete of deployed K8s resources)
#   2. ArgoCD AppProject
#   3. ArgoCD itself        (from EKS)
#   4. Terraform destroy    (EKS, ECR, VPC, IAM, KMS — all AWS resources)
#   5. Terraform state      (S3 bucket + DynamoDB table)
#
# Usage:
#   ./scripts/teardown.sh [--config <path>] [--force]
#
# Options:
#   --config   Path to config.env      [default: ./config.env]
#   --force    Skip the confirmation prompt (USE WITH CAUTION)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
info()    { echo -e "${CYAN}▶ $*${NC}"; }
success() { echo -e "${GREEN}✅ $*${NC}"; }
warn()    { echo -e "${YELLOW}⚠️  $*${NC}"; }
error()   { echo -e "${RED}❌ $*${NC}" >&2; exit 1; }

# ── Argument parsing ──────────────────────────────────────────────────────────
CONFIG_FILE="${ROOT_DIR}/config.env"
FORCE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    --force)  FORCE=true; shift ;;
    -h|--help)
      grep '^#' "$0" | sed 's/^# \{0,1\}//' | head -n 25
      exit 0
      ;;
    *) error "Unknown argument: $1" ;;
  esac
done

# ── Load config ───────────────────────────────────────────────────────────────
[[ ! -f "${CONFIG_FILE}" ]] && error "Config file not found: ${CONFIG_FILE}"
# shellcheck source=/dev/null
source "${CONFIG_FILE}"
[[ -f "${ROOT_DIR}/.bootstrap.env" ]] && source "${ROOT_DIR}/.bootstrap.env"

echo ""
echo -e "${BOLD}${RED}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}${RED}║              ⚠  TEARDOWN — DESTRUCTIVE  ⚠              ║${NC}"
echo -e "${BOLD}${RED}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
warn "This will PERMANENTLY DESTROY:"
echo "  • EKS cluster and all workloads (namespace: dev)"
echo "  • ECR repository and ALL container images"
echo "  • VPC, subnets, NAT gateways, route tables"
echo "  • IAM roles and policies"
echo "  • KMS key (deletion scheduled in 30 days)"
echo "  • Terraform state (S3 bucket: ${TF_STATE_BUCKET:-<unknown>})"
echo "  • DynamoDB lock table: ${TF_LOCK_TABLE:-<unknown>}"
echo ""

# ── Confirmation prompt (unless --force) ──────────────────────────────────────
if [[ "${FORCE}" != true ]]; then
  echo -n "Type 'yes-destroy-all' to confirm: "
  read -r CONFIRMATION
  if [[ "${CONFIRMATION}" != "yes-destroy-all" ]]; then
    echo "Teardown cancelled."
    exit 0
  fi
fi

# ─────────────────────────────────────────────────────────────────────────────
info "Step 1/5 — Reconfigure kubectl..."
# ─────────────────────────────────────────────────────────────────────────────
EKS_CLUSTER_NAME="${PROJECT_NAME}-cluster"
aws eks update-kubeconfig \
  --region "${AWS_REGION}" \
  --name   "${EKS_CLUSTER_NAME}" 2>/dev/null && \
  success "kubectl configured" || \
  warn "Could not configure kubectl (cluster may already be deleted)"

# ─────────────────────────────────────────────────────────────────────────────
info "Step 2/5 — Remove ArgoCD Application and AppProject..."
# ─────────────────────────────────────────────────────────────────────────────
if kubectl get application myapp -n argocd &>/dev/null; then
  info "Deleting ArgoCD Application 'myapp' (cascade deletes dev namespace resources)..."
  kubectl delete application myapp -n argocd --timeout=120s
  success "ArgoCD Application deleted"

  # Wait for dev namespace resources to be cleaned up
  info "Waiting for dev namespace resources to be removed..."
  ELAPSED=0
  while kubectl get namespace dev &>/dev/null && [[ ${ELAPSED} -lt 120 ]]; do
    sleep 5; ELAPSED=$((ELAPSED + 5))
    echo "  [${ELAPSED}s] Waiting for dev namespace cleanup..."
  done
else
  warn "ArgoCD Application 'myapp' not found — skipping"
fi

if kubectl get appproject gitops-eks-project -n argocd &>/dev/null; then
  kubectl delete appproject gitops-eks-project -n argocd
  success "ArgoCD AppProject deleted"
fi

# ─────────────────────────────────────────────────────────────────────────────
info "Step 3/5 — Remove ArgoCD from EKS..."
# ─────────────────────────────────────────────────────────────────────────────
if kubectl get namespace argocd &>/dev/null; then
  ARGOCD_VERSION="v2.13.3"
  kubectl delete -n argocd \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" \
    --ignore-not-found=true 2>/dev/null || true

  kubectl delete namespace argocd --ignore-not-found=true
  success "ArgoCD removed from cluster"
else
  warn "ArgoCD namespace not found — skipping"
fi

# ─────────────────────────────────────────────────────────────────────────────
info "Step 4/5 — Terraform Destroy..."
# ─────────────────────────────────────────────────────────────────────────────
TF_DIR="${ROOT_DIR}/terraform"
cd "${TF_DIR}"

# Re-init to make sure the backend is configured
if [[ -n "${TF_STATE_BUCKET:-}" ]]; then
  terraform init -reconfigure \
    -backend-config="bucket=${TF_STATE_BUCKET}" \
    -backend-config="key=${PROJECT_NAME}/terraform.tfstate" \
    -backend-config="region=${AWS_REGION}" \
    -backend-config="dynamodb_table=${TF_LOCK_TABLE}" \
    -backend-config="encrypt=true" 2>/dev/null || \
    warn "Terraform init failed — state backend may already be removed"
fi

# Regenerate auto tfvars if missing
if [[ ! -f terraform.auto.tfvars ]]; then
  cat > terraform.auto.tfvars <<TFVARS
aws_region     = "${AWS_REGION}"
project_name   = "${PROJECT_NAME}"
environment    = "${ENVIRONMENT}"
github_org     = "${GH_ORG}"
github_app_repo = "${GITHUB_APP_REPO}"
TFVARS
fi

info "Running terraform destroy..."
terraform destroy -auto-approve -input=false || \
  warn "Terraform destroy encountered errors. Some resources may need manual cleanup."

success "Terraform destroy complete"
cd "${ROOT_DIR}"

# ─────────────────────────────────────────────────────────────────────────────
info "Step 5/5 — Remove Terraform Remote State (S3 + DynamoDB)..."
# ─────────────────────────────────────────────────────────────────────────────
if [[ -z "${TF_STATE_BUCKET:-}" ]]; then
  warn "TF_STATE_BUCKET not set — cannot delete state bucket. Delete manually if needed."
else
  # Empty and delete the S3 bucket
  info "Emptying S3 bucket: ${TF_STATE_BUCKET}..."

  # Delete all object versions (versioning enabled)
  aws s3api list-object-versions \
    --bucket "${TF_STATE_BUCKET}" \
    --region "${AWS_REGION}" \
    --query 'Versions[].{Key:Key,VersionId:VersionId}' \
    --output json 2>/dev/null | \
  jq -r '.[] | "--key \(.Key) --version-id \(.VersionId)"' 2>/dev/null | \
  while read -r args; do
    # shellcheck disable=SC2086
    aws s3api delete-object --bucket "${TF_STATE_BUCKET}" --region "${AWS_REGION}" ${args} >/dev/null
  done || true

  # Delete all delete markers
  aws s3api list-object-versions \
    --bucket "${TF_STATE_BUCKET}" \
    --region "${AWS_REGION}" \
    --query 'DeleteMarkers[].{Key:Key,VersionId:VersionId}' \
    --output json 2>/dev/null | \
  jq -r '.[] | "--key \(.Key) --version-id \(.VersionId)"' 2>/dev/null | \
  while read -r args; do
    # shellcheck disable=SC2086
    aws s3api delete-object --bucket "${TF_STATE_BUCKET}" --region "${AWS_REGION}" ${args} >/dev/null
  done || true

  # Delete the bucket
  aws s3api delete-bucket \
    --bucket "${TF_STATE_BUCKET}" \
    --region "${AWS_REGION}" 2>/dev/null && \
    success "S3 bucket deleted: ${TF_STATE_BUCKET}" || \
    warn "Could not delete S3 bucket: ${TF_STATE_BUCKET} — delete manually"

  # Delete DynamoDB table
  aws dynamodb delete-table \
    --table-name "${TF_LOCK_TABLE}" \
    --region "${AWS_REGION}" \
    --output text >/dev/null 2>/dev/null && \
    success "DynamoDB table deleted: ${TF_LOCK_TABLE}" || \
    warn "Could not delete DynamoDB table: ${TF_LOCK_TABLE} — delete manually"
fi

# ── Cleanup local temp files ──────────────────────────────────────────────────
rm -f "${ROOT_DIR}/.bootstrap.env" \
      "${ROOT_DIR}/.argocd-credentials" \
      "${ROOT_DIR}/.github-actions-vars" \
      "${ROOT_DIR}/terraform/terraform.auto.tfvars"

echo ""
echo -e "${BOLD}${GREEN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}${GREEN}║               Teardown Complete                         ║${NC}"
echo -e "${BOLD}${GREEN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo "  All AWS resources have been destroyed."
echo ""
warn "Note: KMS key deletion is SCHEDULED (30-day window)."
echo "      It will be permanently deleted after 30 days."
echo "      To cancel: AWS Console → KMS → 'Cancel deletion'"
echo ""
