#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'
info()    { echo -e "${CYAN}▶ $*${NC}"; }
success() { echo -e "${GREEN}✅ $*${NC}"; }
error()   { echo -e "${RED}❌ $*${NC}" >&2; exit 1; }

CONFIG_FILE="${ROOT_DIR}/config.env"

# ── Load config ─────────────────────────────────────────
[[ ! -f "${CONFIG_FILE}" ]] && error "Config file not found: ${CONFIG_FILE}"
source "${CONFIG_FILE}"
[[ -f "${ROOT_DIR}/.bootstrap.env" ]] && source "${ROOT_DIR}/.bootstrap.env"
[[ -f "${ROOT_DIR}/.github-actions-vars" ]] && source "${ROOT_DIR}/.github-actions-vars"

# ── Validate prerequisites ─────────────────────────────
command -v gh &>/dev/null || error "'gh' not installed"
gh auth status &>/dev/null || error "Run: gh auth login"

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║          GitHub Setup — Repos + Actions Secrets         ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
echo "  Org/User    : ${GH_ORG}"
echo "  App Repo    : ${GITHUB_APP_REPO}"
echo "  GitOps Repo : ${GITHUB_GITOPS_REPO}"
echo ""

# ── Create repo if not exists ──────────────────────────
create_repo_if_not_exists() {
  local repo_name="$1"
  local description="$2"

  if gh repo view "${GH_ORG}/${repo_name}" &>/dev/null; then
    success "Repository already exists: ${GH_ORG}/${repo_name}"
  else
    info "Creating repository: ${repo_name}"
    gh repo create "${GH_ORG}/${repo_name}" \
      --private \
      --description "${description}" \
      --confirm
    success "Created: ${repo_name}"
  fi
}

# ── Push directory to repo (FINAL FIXED) ───────────────
push_to_repo() {
  local source_dir="$1"
  local repo_name="$2"
  local commit_msg="$3"

  TMPDIR="/tmp/gitops-${repo_name}-$$"
  REPO_DIR="${TMPDIR}/repo"

  # Clean + create temp dir
  rm -rf "${TMPDIR}"
  mkdir -p "${REPO_DIR}"

  info "Working dir: ${TMPDIR}"

  # Clone or init repo
  if gh repo clone "${GH_ORG}/${repo_name}" "${REPO_DIR}"; then
    cd "${REPO_DIR}"
  else
    cd "${REPO_DIR}"
    git init
    git remote add origin "https://github.com/${GH_ORG}/${repo_name}.git"
  fi

  # Ensure git initialized
  [ -d ".git" ] || git init

  # Copy files (Windows-safe)
  shopt -s dotglob
  cp -r "${source_dir}/." .

  # Remove nested git if copied
  rm -rf .git

  # Re-init repo cleanly
  git init
  git remote remove origin 2>/dev/null || true
  git remote add origin "https://github.com/${GH_ORG}/${repo_name}.git"

  git config user.name  "GitOps Bootstrap"
  git config user.email "gitops@${GH_ORG}.local"

  git add -A

  if git diff --cached --quiet; then
    success "No changes: ${repo_name}"
  else
    git commit -m "${commit_msg}"
    git push origin HEAD:main --force
    success "Pushed → ${repo_name}"
  fi

  cd "${ROOT_DIR}"
  rm -rf "${TMPDIR}"
}

# ── Step 1 ─────────────────────────────────────────────
info "Step 1/4 — Creating repositories..."
create_repo_if_not_exists "${GITHUB_APP_REPO}" "App Repo"
create_repo_if_not_exists "${GITHUB_GITOPS_REPO}" "GitOps Repo"

# ── Step 2 ─────────────────────────────────────────────
info "Step 2/4 — Pushing code..."
push_to_repo "${ROOT_DIR}/app-repo" "${GITHUB_APP_REPO}" "initial commit app"
push_to_repo "${ROOT_DIR}/gitops-repo" "${GITHUB_GITOPS_REPO}" "initial commit gitops"

# ── Step 3 ─────────────────────────────────────────────
info "Step 3/4 — Setting GitHub Variables..."
APP_REPO_FULL="${GH_ORG}/${GITHUB_APP_REPO}"

set_var() {
  gh variable set "$1" --repo "${APP_REPO_FULL}" --body "$2"
  success "Variable set: $1"
}

set_var "AWS_REGION" "${AWS_REGION}"
set_var "GH_ORG" "${GH_ORG}"
set_var "GITOPS_REPO" "${GITHUB_GITOPS_REPO}"

# ── Step 4 ─────────────────────────────────────────────
info "Step 4/4 — Setting GitHub Secrets..."

gh secret set "GITOPS_PAT" \
  --repo "${APP_REPO_FULL}" \
  --body "${GITHUB_PAT}"

success "Secret set: GITOPS_PAT"

echo ""
echo -e "${BOLD}✔ GitHub setup completed successfully${NC}"
echo "App Repo    : https://github.com/${GH_ORG}/${GITHUB_APP_REPO}"
echo "GitOps Repo : https://github.com/${GH_ORG}/${GITHUB_GITOPS_REPO}"