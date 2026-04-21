#!/usr/bin/env bash
# =============================================================================
# setup-github.sh
#
# Creates GitHub repositories, pushes code, and configures GitHub Actions
# variables and secrets — all without any manual UI interaction.
#
# Requires: GitHub CLI (gh) — https://cli.github.com
#           gh auth login must have been run first.
#
# Usage:
#   ./scripts/setup-github.sh [--config <path>]
#
# What it does:
#   1. Creates app-repo  on GitHub (if it doesn't exist)
#   2. Creates gitops-repo on GitHub (if it doesn't exist)
#   3. Pushes app-repo  code (Dockerfile, CI workflow, source, scripts)
#   4. Pushes gitops-repo manifests (K8s YAMLs)
#   5. Sets all required GitHub Actions Variables on app-repo
#   6. Sets GITOPS_PAT secret on app-repo
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'
info()    { echo -e "${CYAN}▶ $*${NC}"; }
success() { echo -e "${GREEN}✅ $*${NC}"; }
error()   { echo -e "${RED}❌ $*${NC}" >&2; exit 1; }

# ── Argument parsing ──────────────────────────────────────────────────────────
CONFIG_FILE="${ROOT_DIR}/config.env"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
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
[[ -f "${ROOT_DIR}/.github-actions-vars" ]] && source "${ROOT_DIR}/.github-actions-vars"

# ── Validate prerequisites ────────────────────────────────────────────────────
command -v gh &>/dev/null || \
  error "'gh' (GitHub CLI) not found.\nInstall: https://cli.github.com\nThen run: gh auth login"

gh auth status &>/dev/null || \
  error "GitHub CLI is not authenticated.\nRun: gh auth login"

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║          GitHub Setup — Repos + Actions Secrets         ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
echo "  Org/User    : ${GH_ORG}"
echo "  App Repo    : ${GITHUB_APP_REPO}"
echo "  GitOps Repo : ${GITHUB_GITOPS_REPO}"
echo ""

# ── Helper: create repo if it doesn't exist ───────────────────────────────────
create_repo_if_not_exists() {
  local repo_name="$1"
  local description="$2"

  if gh repo view "${GH_ORG}/${repo_name}" &>/dev/null; then
    success "Repository already exists: ${GH_ORG}/${repo_name}"
  else
    info "Creating repository: ${GH_ORG}/${repo_name}..."
    gh repo create "${GH_ORG}/${repo_name}" \
      --private \
      --description "${description}" \
      --confirm 2>/dev/null || \
    gh repo create "${GH_ORG}/${repo_name}" \
      --private \
      --description "${description}"
    success "Created: https://github.com/${GH_ORG}/${repo_name}"
  fi
}

# ── Helper: push directory to GitHub repo ─────────────────────────────────────
push_to_repo() {
  local source_dir="$1"
  local repo_name="$2"
  local commit_msg="$3"

  TMPDIR="$(mktemp -d)"
  trap 'rm -rf "${TMPDIR}"' RETURN

  # Clone the repo (or init if empty)
  if gh repo clone "${GH_ORG}/${repo_name}" "${TMPDIR}/repo" 2>/dev/null; then
    cd "${TMPDIR}/repo"
  else
    mkdir "${TMPDIR}/repo"
    cd "${TMPDIR}/repo"
    git init
    git remote add origin "https://github.com/${GH_ORG}/${repo_name}.git"
  fi

  # Copy source content (preserve hidden files like .github, .dockerignore)
  rsync -a --exclude='.git' "${source_dir}/" .

  git config user.name  "GitOps Bootstrap"
  git config user.email "gitops@${GH_ORG}.local"
  git add -A

  if git diff --cached --quiet; then
    success "No changes to push to ${repo_name} — already up to date"
  else
    git commit -m "${commit_msg}"
    git push origin HEAD:main --force-with-lease 2>/dev/null || \
    git push origin HEAD:main --force
    success "Pushed to: https://github.com/${GH_ORG}/${repo_name}"
  fi

  cd "${ROOT_DIR}"
}

# ─────────────────────────────────────────────────────────────────────────────
info "Step 1/4 — Creating GitHub repositories..."
# ─────────────────────────────────────────────────────────────────────────────
create_repo_if_not_exists \
  "${GITHUB_APP_REPO}" \
  "GitOps EKS — Application source code (CI builds Docker image)"

create_repo_if_not_exists \
  "${GITHUB_GITOPS_REPO}" \
  "GitOps EKS — Kubernetes manifests (ArgoCD watches this repo)"

# ─────────────────────────────────────────────────────────────────────────────
info "Step 2/4 — Pushing code to repositories..."
# ─────────────────────────────────────────────────────────────────────────────
push_to_repo \
  "${ROOT_DIR}/app-repo" \
  "${GITHUB_APP_REPO}" \
  "chore: initial commit — GitOps EKS application"

push_to_repo \
  "${ROOT_DIR}/gitops-repo" \
  "${GITHUB_GITOPS_REPO}" \
  "chore: initial commit — GitOps EKS manifests"

# ─────────────────────────────────────────────────────────────────────────────
info "Step 3/4 — Setting GitHub Actions Repository Variables on app-repo..."
# ─────────────────────────────────────────────────────────────────────────────
APP_REPO_FULL="${GH_ORG}/${GITHUB_APP_REPO}"

# Load outputs from deploy.sh (saved in .github-actions-vars)
TF_DIR="${ROOT_DIR}/terraform"
AWS_ROLE_ARN_VAL="$(cd "${TF_DIR}" && terraform output -raw github_actions_role_arn 2>/dev/null || echo "${AWS_ROLE_ARN:-}")"
ECR_REPO_URL_VAL="$(cd "${TF_DIR}" && terraform output -raw ecr_repository_url 2>/dev/null || echo "${ECR_REPOSITORY:-}")"
# Strip the registry prefix to get just the repo name (e.g. gitops-eks/myapp)
ECR_REPO_NAME_VAL="${ECR_REPO_URL_VAL#*.amazonaws.com/}"

set_var() {
  local name="$1" value="$2"
  gh variable set "${name}" \
    --repo "${APP_REPO_FULL}" \
    --body "${value}"
  success "Variable set: ${name}"
}

set_var "AWS_REGION"      "${AWS_REGION}"
set_var "AWS_ROLE_ARN"    "${AWS_ROLE_ARN_VAL}"
set_var "ECR_REPOSITORY"  "${ECR_REPO_NAME_VAL}"
set_var "GH_ORG"          "${GH_ORG}"
set_var "GITOPS_REPO"     "${GITHUB_GITOPS_REPO}"

# ─────────────────────────────────────────────────────────────────────────────
info "Step 4/4 — Setting GitHub Actions Secrets on app-repo..."
# ─────────────────────────────────────────────────────────────────────────────
gh secret set "GITOPS_PAT" \
  --repo "${APP_REPO_FULL}" \
  --body "${GITHUB_PAT}"
success "Secret set: GITOPS_PAT"

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║                    GitHub Setup Complete                ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo "  App Repo    : https://github.com/${GH_ORG}/${GITHUB_APP_REPO}"
echo "  GitOps Repo : https://github.com/${GH_ORG}/${GITHUB_GITOPS_REPO}"
echo ""
echo -e "${BOLD}  To trigger the first CI pipeline run:${NC}"
echo "  cd /tmp && git clone https://github.com/${GH_ORG}/${GITHUB_APP_REPO}.git"
echo "  cd ${GITHUB_APP_REPO}"
echo "  echo '# trigger' >> src/app.py && git add . && git commit -m 'chore: trigger first CI run'"
echo "  git push origin main"
echo ""
echo -e "${BOLD}  Or use the GitHub UI:${NC}"
echo "  https://github.com/${GH_ORG}/${GITHUB_APP_REPO}/actions"
echo ""
