#!/usr/bin/env bash
# =============================================================================
# rollback.sh
#
# Performs a GitOps rollback by reverting deployment commits in the gitops-repo.
# ArgoCD detects the Git change and automatically restores the previous image.
#
# Usage:
#   ./scripts/rollback.sh [--config <path>] [--steps N | --commit SHA]
#
# Arguments:
#   --config   Path to config.env                       [default: ./config.env]
#   --steps N  Roll back N deployment commits           [default: 1]
#   --commit   Roll back to a specific git commit SHA
#   --dry-run  Show what would be reverted without pushing
#
# Examples:
#   ./scripts/rollback.sh                    # Revert the latest deployment
#   ./scripts/rollback.sh --steps 2          # Revert the last 2 deployments
#   ./scripts/rollback.sh --commit abc1234   # Roll back to a specific commit
#   ./scripts/rollback.sh --dry-run          # Preview only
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
STEPS=1
TARGET_COMMIT=""
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)   CONFIG_FILE="$2"; shift 2 ;;
    --steps)    STEPS="$2";       shift 2 ;;
    --commit)   TARGET_COMMIT="$2"; shift 2 ;;
    --dry-run)  DRY_RUN=true;     shift ;;
    -h|--help)
      grep '^#' "$0" | sed 's/^# \{0,1\}//' | head -n 30
      exit 0
      ;;
    *) error "Unknown argument: $1" ;;
  esac
done

# ── Validate ──────────────────────────────────────────────────────────────────
[[ ! -f "${CONFIG_FILE}" ]] && error "Config file not found: ${CONFIG_FILE}"
# shellcheck source=/dev/null
source "${CONFIG_FILE}"

if [[ -n "${TARGET_COMMIT}" && "${STEPS}" -ne 1 ]]; then
  error "Cannot use both --commit and --steps together. Choose one."
fi

if ! [[ "${STEPS}" =~ ^[1-9][0-9]*$ ]]; then
  error "--steps must be a positive integer. Got: ${STEPS}"
fi

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║                   GitOps Rollback                       ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
[[ "${DRY_RUN}" == true ]] && warn "DRY RUN MODE — no changes will be pushed"
echo ""

# ── Clone gitops-repo to temp directory ──────────────────────────────────────
GITOPS_REPO_URL="https://github.com/${GH_ORG}/${GITHUB_GITOPS_REPO}.git"
TMPDIR="$(mktemp -d)"
# Cleanup on any exit
trap 'rm -rf "${TMPDIR}"; echo "Cleaned up temp directory."' EXIT

info "Cloning ${GITOPS_REPO_URL}..."
git clone --depth=50 "${GITOPS_REPO_URL}" "${TMPDIR}/gitops-repo"
cd "${TMPDIR}/gitops-repo"

git config user.name  "GitOps Rollback Bot"
git config user.email "gitops-rollback@${GH_ORG}.local"

# ── Show recent deployment history ───────────────────────────────────────────
MANIFEST="apps/myapp/deployment.yaml"
echo ""
info "Recent deployment commits in ${MANIFEST}:"
git log --oneline --follow -- "${MANIFEST}" | head -15
echo ""

# ── Determine what to revert ──────────────────────────────────────────────────
if [[ -n "${TARGET_COMMIT}" ]]; then
  # Roll back to a specific commit: restore the file at that commit
  info "Rolling back to state at commit: ${TARGET_COMMIT}"

  # Verify the commit exists
  git cat-file -e "${TARGET_COMMIT}^{commit}" 2>/dev/null || \
    error "Commit not found: ${TARGET_COMMIT}"

  PREVIOUS_IMAGE="$(git show "${TARGET_COMMIT}:${MANIFEST}" | grep '^\s*image:' | awk '{print $2}' || true)"
  info "Target image: ${PREVIOUS_IMAGE}"

  if [[ "${DRY_RUN}" == true ]]; then
    warn "[DRY RUN] Would restore ${MANIFEST} to state at ${TARGET_COMMIT}"
    warn "[DRY RUN] Target image: ${PREVIOUS_IMAGE}"
    exit 0
  fi

  git checkout "${TARGET_COMMIT}" -- "${MANIFEST}"
  git add "${MANIFEST}"
  git commit -m "revert(deploy): rollback myapp to commit ${TARGET_COMMIT}

  Rollback triggered manually.
  Restoring deployment.yaml to state at ${TARGET_COMMIT}.
  Target image: ${PREVIOUS_IMAGE}"

else
  # Revert the last N deployment commits
  DEPLOY_COMMITS="$(git log --oneline --follow -- "${MANIFEST}" \
    | grep -E '^[a-f0-9]+ (chore|fix|revert)\(deploy\)' \
    | head -"${STEPS}" \
    | awk '{print $1}')"

  if [[ -z "${DEPLOY_COMMITS}" ]]; then
    DEPLOY_COMMITS="$(git log --oneline --follow -- "${MANIFEST}" \
      | head -"${STEPS}" \
      | awk '{print $1}')"
  fi

  if [[ -z "${DEPLOY_COMMITS}" ]]; then
    error "No commits found for ${MANIFEST}. Nothing to revert."
  fi

  echo ""
  info "Will revert these ${STEPS} commit(s):"
  while IFS= read -r sha; do
    git log --oneline -1 "${sha}"
  done <<< "${DEPLOY_COMMITS}"
  echo ""

  if [[ "${DRY_RUN}" == true ]]; then
    warn "[DRY RUN] Would revert the commits listed above."
    warn "[DRY RUN] No changes pushed."
    exit 0
  fi

  # Revert each commit (from oldest to newest to avoid conflicts)
  SORTED_COMMITS="$(echo "${DEPLOY_COMMITS}" | tac)"
  while IFS= read -r sha; do
    info "Reverting commit: ${sha}"
    git revert --no-edit "${sha}"
  done <<< "${SORTED_COMMITS}"
fi

# ── Verify what we're about to push ──────────────────────────────────────────
REVERTED_IMAGE="$(grep '^\s*image:' "${MANIFEST}" | awk '{print $2}')"
info "Deployment will roll back to image: ${REVERTED_IMAGE}"

# ── Push with retry ───────────────────────────────────────────────────────────
info "Pushing rollback to ${GITOPS_REPO_URL}..."
MAX_RETRIES=3
for attempt in $(seq 1 ${MAX_RETRIES}); do
  if git push origin main; then
    success "Rollback pushed to gitops-repo."
    break
  fi
  if [[ ${attempt} -lt ${MAX_RETRIES} ]]; then
    warn "Push attempt ${attempt} failed — rebasing and retrying..."
    git pull --rebase origin main
  else
    error "All ${MAX_RETRIES} push attempts failed."
  fi
done

# ── Wait for ArgoCD to sync the rollback ─────────────────────────────────────
echo ""
info "Waiting for ArgoCD to detect and sync the rollback (up to 3 min)..."

SYNC_TIMEOUT=180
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

echo ""
if [[ "${SYNC_STATUS}" == "Synced" && "${HEALTH_STATUS}" == "Healthy" ]]; then
  success "Rollback complete! ArgoCD is Synced + Healthy."
  echo ""
  echo "  Rolled back to image: ${REVERTED_IMAGE}"
  echo "  Verify: kubectl get pods -n dev"
  echo "  Verify: kubectl describe deployment myapp -n dev | grep Image"
else
  warn "ArgoCD has not yet confirmed Synced+Healthy."
  warn "Check ArgoCD UI: kubectl port-forward svc/argocd-server -n argocd 8080:443"
fi
echo ""
