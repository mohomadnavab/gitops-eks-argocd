#!/usr/bin/env bash
# =============================================================================
# deploy.sh
#
# Fully automated, zero-manual-input deployment:
#   1. Validates prerequisites (tools + config)
#   2. Bootstraps Terraform remote state (S3 + DynamoDB)
#   3. Runs Terraform (init → validate → plan → apply)
#   4. Configures kubectl for the EKS cluster
#   5. Installs ArgoCD on EKS
#   6. Registers the GitOps repository with ArgoCD (via K8s secret)
#   7. Creates ArgoCD AppProject (namespace-scoped isolation)
#   8. Creates ArgoCD Application (watches gitops-repo, syncs to dev)
#   9. Waits for the Application to reach Synced+Healthy
#  10. Prints a status summary
#
# Usage:
#   ./scripts/deploy.sh [--config <path>] [--skip-terraform] [--skip-argocd]
#
# Options:
#   --config           Path to config.env      [default: ./config.env]
#   --skip-terraform   Skip Terraform steps (infra already exists)
#   --skip-argocd      Skip ArgoCD install/configure (already installed)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
info()    { echo -e "${CYAN}▶ $*${NC}"; }
success() { echo -e "${GREEN}✅ $*${NC}"; }
warn()    { echo -e "${YELLOW}⚠️  $*${NC}"; }
error()   { echo -e "${RED}❌ $*${NC}" >&2; exit 1; }
step()    { echo -e "\n${BOLD}════════════════════════════════════════${NC}"; \
            echo -e "${BOLD} STEP $*${NC}"; \
            echo -e "${BOLD}════════════════════════════════════════${NC}"; }

# ── Argument parsing ──────────────────────────────────────────────────────────
CONFIG_FILE="${ROOT_DIR}/config.env"
SKIP_TERRAFORM=false
SKIP_ARGOCD=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)           CONFIG_FILE="$2"; shift 2 ;;
    --skip-terraform)   SKIP_TERRAFORM=true; shift ;;
    --skip-argocd)      SKIP_ARGOCD=true; shift ;;
    -h|--help)
      grep '^#' "$0" | sed 's/^# \{0,1\}//' | head -n 30
      exit 0
      ;;
    *) error "Unknown argument: $1" ;;
  esac
done

# ── Load config ───────────────────────────────────────────────────────────────
[[ ! -f "${CONFIG_FILE}" ]] && \
  error "Config file not found: ${CONFIG_FILE}\nRun: cp config.env.example config.env && edit config.env"

# shellcheck source=/dev/null
source "${CONFIG_FILE}"

# ── Validate required config ──────────────────────────────────────────────────
REQUIRED_VARS=(
  AWS_REGION PROJECT_NAME ENVIRONMENT
  GH_ORG GITHUB_APP_REPO GITHUB_GITOPS_REPO GITHUB_PAT
)
for var in "${REQUIRED_VARS[@]}"; do
  if [[ -z "${!var:-}" ]]; then
    error "Required variable '${var}' is not set in ${CONFIG_FILE}"
  fi
done

[[ "${GITHUB_PAT}" == ghp_xxx* ]] && \
  error "GITHUB_PAT in ${CONFIG_FILE} still has the example placeholder value. Set a real PAT."

GITOPS_REPO_URL="https://github.com/${GH_ORG}/${GITHUB_GITOPS_REPO}.git"

# ── Print banner ──────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║     GitOps EKS + ArgoCD — Full Automated Deployment     ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
echo "  Project     : ${PROJECT_NAME}"
echo "  Environment : ${ENVIRONMENT}"
echo "  Region      : ${AWS_REGION}"
echo "  GitHub Org  : ${GH_ORG}"
echo "  App Repo    : ${GITHUB_APP_REPO}"
echo "  GitOps Repo : ${GITHUB_GITOPS_REPO}"
echo ""

# ─────────────────────────────────────────────────────────────────────────────
step "1/10 — Checking Prerequisites"
# ─────────────────────────────────────────────────────────────────────────────
check_tool() {
  if command -v "$1" &>/dev/null; then
    local version
    version="$($2 2>&1 | head -1)"
    success "$1 found: ${version}"
  else
    error "Required tool '$1' not found. Install it and retry.\n  $3"
  fi
}

check_tool aws        "aws --version"          "https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html"
check_tool terraform  "terraform version"       "https://developer.hashicorp.com/terraform/downloads"
check_tool kubectl    "kubectl version --client" "https://kubernetes.io/docs/tasks/tools/"
check_tool helm       "helm version"             "https://helm.sh/docs/intro/install/"
check_tool curl       "curl --version"           "apt install curl / brew install curl"
check_tool envsubst   "envsubst --version"       "apt install gettext / brew install gettext"

# Validate AWS credentials
info "Validating AWS credentials..."
AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" || \
  error "AWS credentials are invalid or not configured.\nRun: aws configure"
success "AWS credentials valid — Account: ${AWS_ACCOUNT_ID}"

# ─────────────────────────────────────────────────────────────────────────────
step "2/10 — Bootstrap Terraform Remote State"
# ─────────────────────────────────────────────────────────────────────────────
bash "${SCRIPT_DIR}/bootstrap.sh" --config "${CONFIG_FILE}"

# Load the values derived by bootstrap.sh
# shellcheck source=/dev/null
source "${ROOT_DIR}/.bootstrap.env"

# ─────────────────────────────────────────────────────────────────────────────
step "3/10 — Terraform: Init, Validate, Plan, Apply"
# ─────────────────────────────────────────────────────────────────────────────
if [[ "${SKIP_TERRAFORM}" == true ]]; then
  warn "Skipping Terraform (--skip-terraform flag set)"
else
  TF_DIR="${ROOT_DIR}/terraform"
  cd "${TF_DIR}"

  info "terraform init..."
  terraform init -reconfigure \
    -backend-config="bucket=${TF_STATE_BUCKET}" \
    -backend-config="key=${PROJECT_NAME}/terraform.tfstate" \
    -backend-config="region=${AWS_REGION}" \
    -backend-config="dynamodb_table=${TF_LOCK_TABLE}" \
    -backend-config="encrypt=true"

  info "terraform validate..."
  terraform validate
  success "Terraform configuration is valid"

  # Generate auto tfvars from config.env so nothing is hardcoded
  info "Generating terraform.auto.tfvars..."
  cat > terraform.auto.tfvars <<TFVARS
aws_region              = "${AWS_REGION}"
aws_profile             = "${AWS_PROFILE:-default}"
project_name            = "${PROJECT_NAME}"
environment             = "${ENVIRONMENT}"
github_org              = "${GH_ORG}"
github_app_repo         = "${GITHUB_APP_REPO}"
ecr_repo_name           = "${ECR_REPO_NAME:-myapp}"
eks_cluster_version     = "${EKS_CLUSTER_VERSION:-1.31}"
eks_public_access_cidrs = ${EKS_PUBLIC_ACCESS_CIDRS:-["0.0.0.0/0"]}
TFVARS

  info "terraform plan..."
  terraform plan -out=tfplan -input=false

  info "terraform apply..."
  terraform apply -input=false tfplan

  success "Terraform apply complete"
  rm -f tfplan

  cd "${ROOT_DIR}"
fi

# ─────────────────────────────────────────────────────────────────────────────
step "4/10 — Configure kubectl"
# ─────────────────────────────────────────────────────────────────────────────
EKS_CLUSTER_NAME="$(cd "${ROOT_DIR}/terraform" && terraform output -raw eks_cluster_name)"
ECR_REPO_URL="$(cd "${ROOT_DIR}/terraform" && terraform output -raw ecr_repository_url)"
GH_ROLE_ARN="$(cd "${ROOT_DIR}/terraform" && terraform output -raw github_actions_role_arn)"

info "Updating kubeconfig for cluster: ${EKS_CLUSTER_NAME}..."
aws eks update-kubeconfig \
  --region "${AWS_REGION}" \
  --name   "${EKS_CLUSTER_NAME}"

info "Waiting for EKS nodes to be Ready..."
kubectl wait node --all --for=condition=Ready --timeout=300s
NODE_COUNT="$(kubectl get nodes --no-headers | grep -c Ready || true)"
success "EKS cluster ready — ${NODE_COUNT} node(s) Ready"

# ─────────────────────────────────────────────────────────────────────────────
step "5/10 — Install ArgoCD"
# ─────────────────────────────────────────────────────────────────────────────
if [[ "${SKIP_ARGOCD}" == true ]]; then
  warn "Skipping ArgoCD install (--skip-argocd flag set)"
else
  ARGOCD_VERSION="v2.13.3"   # Latest stable — update as needed
  ARGOCD_MANIFEST="https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

  info "Creating argocd namespace..."
  kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -

  info "Installing ArgoCD ${ARGOCD_VERSION}..."
  kubectl apply -n argocd -f "${ARGOCD_MANIFEST}"

  info "Waiting for ArgoCD deployments to be available (up to 5 min)..."
  kubectl wait deployment \
    --all \
    --namespace argocd \
    --for=condition=Available \
    --timeout=300s

  success "ArgoCD installed and running"

  # ── Save ArgoCD admin password ───────────────────────────────────────────
  ARGOCD_PASSWORD="$(kubectl get secret argocd-initial-admin-secret \
    -n argocd \
    -o jsonpath="{.data.password}" | base64 -d)"

  ARGOCD_CREDS_FILE="${ROOT_DIR}/.argocd-credentials"
  cat > "${ARGOCD_CREDS_FILE}" <<EOF
ARGOCD_URL=https://localhost:8080
ARGOCD_USERNAME=admin
ARGOCD_PASSWORD=${ARGOCD_PASSWORD}
EOF
  chmod 600 "${ARGOCD_CREDS_FILE}"

  success "ArgoCD admin credentials saved to: .argocd-credentials (gitignored)"
  echo "  Username : admin"
  echo "  Password : ${ARGOCD_PASSWORD}"
  echo "  (Access UI: kubectl port-forward svc/argocd-server -n argocd 8080:443)"
fi

# ─────────────────────────────────────────────────────────────────────────────
step "6/10 — Register GitOps Repository with ArgoCD"
# ─────────────────────────────────────────────────────────────────────────────
info "Creating ArgoCD repository secret for: ${GITOPS_REPO_URL}..."

# Register via Kubernetes Secret (no argocd CLI required — fully automated)
kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: argocd-gitops-repo-secret
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
type: Opaque
stringData:
  type: git
  url: ${GITOPS_REPO_URL}
  username: git
  password: ${GITHUB_PAT}
EOF

success "GitOps repository registered with ArgoCD"

# ─────────────────────────────────────────────────────────────────────────────
step "7/10 — Apply ArgoCD AppProject"
# ─────────────────────────────────────────────────────────────────────────────
info "Applying AppProject (scoped to dev namespace only)..."
export GITOPS_REPO_URL
envsubst < "${ROOT_DIR}/gitops-repo/argocd/appproject.yaml" | kubectl apply -f -
success "AppProject 'gitops-eks-project' applied"

# ─────────────────────────────────────────────────────────────────────────────
step "8/10 — Apply ArgoCD Application"
# ─────────────────────────────────────────────────────────────────────────────
info "Applying Application (source: ${GITOPS_REPO_URL})..."
export GITOPS_REPO_URL
envsubst < "${ROOT_DIR}/gitops-repo/argocd/application.yaml" | kubectl apply -f -
success "ArgoCD Application 'myapp' applied"

# ── Wait for ArgoCD to sync ───────────────────────────────────────────────────
info "Waiting for ArgoCD to sync the Application (up to 5 min)..."
SYNC_TIMEOUT=300
ELAPSED=0
INTERVAL=10

while [[ ${ELAPSED} -lt ${SYNC_TIMEOUT} ]]; do
  SYNC_STATUS="$(kubectl get application myapp -n argocd \
    -o jsonpath='{.status.sync.status}' 2>/dev/null || echo "Unknown")"
  HEALTH_STATUS="$(kubectl get application myapp -n argocd \
    -o jsonpath='{.status.health.status}' 2>/dev/null || echo "Unknown")"

  echo "  [${ELAPSED}s] Sync: ${SYNC_STATUS} | Health: ${HEALTH_STATUS}"

  if [[ "${SYNC_STATUS}" == "Synced" && "${HEALTH_STATUS}" == "Healthy" ]]; then
    break
  fi

  sleep ${INTERVAL}
  ELAPSED=$((ELAPSED + INTERVAL))
done

if [[ "${SYNC_STATUS}" != "Synced" ]] || [[ "${HEALTH_STATUS}" != "Healthy" ]]; then
  warn "ArgoCD Application is not yet Synced+Healthy after ${SYNC_TIMEOUT}s."
  warn "This is expected on first deploy (PLACEHOLDER_IMAGE in manifest)."
  warn "After running setup-github.sh and triggering CI, ArgoCD will sync automatically."
else
  success "ArgoCD Application: Synced + Healthy"
fi

# ─────────────────────────────────────────────────────────────────────────────
step "9/10 — Save GitHub Actions Configuration"
# ─────────────────────────────────────────────────────────────────────────────
GH_VARS_FILE="${ROOT_DIR}/.github-actions-vars"
cat > "${GH_VARS_FILE}" <<EOF
# GitHub Actions Repository Variables (for app-repo)
# These are set automatically by setup-github.sh, or manually in GitHub UI
AWS_REGION=${AWS_REGION}
AWS_ROLE_ARN=${GH_ROLE_ARN}
ECR_REPOSITORY=${ECR_REPO_URL#*.amazonaws.com/}
GH_ORG=${GH_ORG}
GITOPS_REPO=${GITHUB_GITOPS_REPO}
# Secret: GITOPS_PAT=${GITHUB_PAT}
EOF
chmod 600 "${GH_VARS_FILE}"
success "GitHub Actions variables saved to: .github-actions-vars"

# ─────────────────────────────────────────────────────────────────────────────
step "10/10 — Deployment Summary"
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║                  Deployment Summary                     ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${GREEN}EKS Cluster  ${NC}: ${EKS_CLUSTER_NAME}"
echo -e "  ${GREEN}ECR Repo     ${NC}: ${ECR_REPO_URL}"
echo -e "  ${GREEN}GitOps Repo  ${NC}: ${GITOPS_REPO_URL}"
echo -e "  ${GREEN}ArgoCD App   ${NC}: myapp (namespace: dev)"
echo ""
echo -e "${BOLD}  Next Steps:${NC}"
echo "  1. Run: ./scripts/setup-github.sh"
echo "     → Creates GitHub repos, pushes code, sets Actions secrets"
echo ""
echo "  2. Push any change to app-repo/main → CI pipeline triggers automatically"
echo "     → Docker image built → pushed to ECR → manifest updated → ArgoCD deploys"
echo ""
echo "  3. Access ArgoCD UI:"
echo "     kubectl port-forward svc/argocd-server -n argocd 8080:443"
echo "     Open: https://localhost:8080  (credentials in .argocd-credentials)"
echo ""
echo "  4. Rollback: ./scripts/rollback.sh --steps 1"
echo ""
