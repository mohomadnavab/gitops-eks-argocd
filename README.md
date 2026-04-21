# GitOps for Amazon EKS using ArgoCD
### Production-Ready | Fully Automated | Zero Manual Intervention

> **All audit issues fixed.** This is a complete, end-to-end GitOps pipeline.
> Every step from infrastructure provisioning to deployment and rollback runs
> with a single command. No manual AWS Console, no manual kubectl, no manual
> GitHub UI interaction required.

---

## Table of Contents
1. [Architecture Overview](#architecture-overview)
2. [How Everything Works](#how-everything-works)
3. [Project Structure](#project-structure)
4. [Prerequisites](#prerequisites)
5. [Step-by-Step Execution](#step-by-step-execution)
6. [CI Pipeline — How It Works](#ci-pipeline--how-it-works)
7. [ArgoCD — How It Works](#argocd--how-it-works)
8. [Rollback Guide](#rollback-guide)
9. [Teardown](#teardown)
10. [Troubleshooting](#troubleshooting)
11. [Audit Fixes Applied](#audit-fixes-applied)

---

## Architecture Overview

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                          Developer Pushes to main                            │
│                     git push origin main (app-repo)                          │
└───────────────────────────────┬─────────────────────────────────────────────┘
                                │ triggers GitHub Actions
                                ▼
┌─────────────────────────────────────────────────────────────────────────────┐
│                      GitHub Actions CI Pipeline                              │
│                                                                             │
│   Job 1: test        → pytest (fails fast on broken code)                   │
│   Job 2: build       → docker build (no ARG mismatch, no dead cache)        │
│           push       → ECR  tag: sha-<commit>  (IMMUTABLE)                  │
│           update     → yq patches deployment.yaml in gitops-repo            │
│           commit     → git commit + push with rebase-retry                  │
└───────────────────────────────┬─────────────────────────────────────────────┘
                                │ manifest updated in gitops-repo
                                ▼
┌─────────────────────────────────────────────────────────────────────────────┐
│                         gitops-repo (main branch)                           │
│                                                                             │
│   apps/myapp/                                                               │
│   ├── namespace.yaml        dev namespace                                   │
│   ├── deployment.yaml  ←─── image: <ecr>:sha-<commit>  (updated by CI)     │
│   ├── service.yaml          ClusterIP service                               │
│   └── pdb.yaml              minAvailable: 1  (zero-downtime)               │
└───────────────────────────────┬─────────────────────────────────────────────┘
                                │ ArgoCD polls every 3 min (or webhook)
                                ▼
┌─────────────────────────────────────────────────────────────────────────────┐
│                  ArgoCD (running inside EKS, argocd namespace)              │
│                                                                             │
│   Application: myapp                                                        │
│   Project:     gitops-eks-project  (restricted to dev namespace only)       │
│   selfHeal:    true  → reverts manual kubectl changes                       │
│   prune:       true  → removes resources deleted from Git                   │
│   retry:       limit=5, backoff=5s→3m                                       │
│                                                                             │
│   On diff detected → kubectl apply → Rolling update → dev namespace         │
└─────────────────────────────────────────────────────────────────────────────┘
                                │
                                ▼
┌─────────────────────────────────────────────────────────────────────────────┐
│                     Amazon EKS (namespace: dev)                             │
│                                                                             │
│   Deployment: myapp   2 replicas, RollingUpdate, maxUnavailable=0          │
│   Probes: startupProbe + livenessProbe + readinessProbe                     │
│   Security: non-root, readOnlyRootFilesystem, drop ALL caps, emptyDir/tmp  │
│   Spread: topologySpreadConstraints across nodes (ScheduleAnyway)           │
└─────────────────────────────────────────────────────────────────────────────┘

Rollback Flow:
  ./scripts/rollback.sh --steps 1
  → Reverts deployment commit in gitops-repo → git push
  → ArgoCD detects → syncs → previous image restored automatically
```

---

## How Everything Works

### 1. Infrastructure (Terraform)
Terraform provisions all AWS resources in one `apply`:
- **VPC** — 2 public + 2 private subnets across 2 AZs, one NAT per AZ (HA)
- **EKS** — Kubernetes 1.31 cluster with managed node group (AL2023 AMI)
- **ECR** — Immutable-tagged image repository with lifecycle policy
- **IAM** — GitHub Actions OIDC role (no static credentials), EKS roles
- **KMS** — Encrypts Kubernetes secrets at rest
- **VPC Flow Logs** — Network traffic audit trail
- **Security Groups** — Explicit, Terraform-managed SGs for cluster and nodes
- **IMDSv2** — Enforced on all EKS nodes via launch template

### 2. CI Pipeline (GitHub Actions)
When code is pushed to `main` in `app-repo`:
1. **Test job** — runs pytest; build job is blocked until all tests pass
2. **AWS auth** — GitHub OIDC token → assumes IAM role (no stored secrets)
3. **Docker build** — multi-stage build, non-root user, minimal image
4. **ECR push** — tag `sha-<commit>` (immutable, reproducible)
5. **Manifest update** — `yq` precisely updates `deployment.yaml` image field
6. **GitOps commit** — pushes to `gitops-repo` with rebase-retry (race-safe)
7. **Concurrency group** — serializes CI runs, no concurrent manifest updates

### 3. ArgoCD (Continuous Deployment)
- Watches `gitops-repo/main`, path `apps/myapp/`
- Detects diff every ~3 minutes (or immediately via GitHub webhook)
- On change: `kubectl apply` the manifests → rolling update in `dev` namespace
- `selfHeal: true` → if someone manually changes the cluster, ArgoCD reverts it
- `prune: true` → if a resource is removed from Git, ArgoCD deletes it
- ArgoCD runs in its own `argocd` namespace, completely isolated from `dev`

### 4. Rollback (Git-based)
No `kubectl rollout undo`. No ArgoCD UI clicks. Pure Git:
```bash
./scripts/rollback.sh --steps 1
```
This script:
1. Clones `gitops-repo`
2. Finds the previous deployment commit
3. Creates a `git revert` commit
4. Pushes to `gitops-repo/main`
5. ArgoCD detects the change → restores the previous image → waits and confirms

---

## Project Structure

```
gitops-eks-argocd/
│
├── config.env.example          ← FILL THIS IN (one-time setup)
├── .gitignore
│
├── terraform/                  ← AWS Infrastructure (EKS, ECR, VPC, IAM)
│   ├── backend.tf              ← Remote state (S3 + DynamoDB)
│   ├── providers.tf            ← Terraform ≥1.10, AWS ~>5.80
│   ├── main.tf                 ← All resources (all audit fixes applied)
│   ├── variables.tf            ← Typed vars with validation blocks
│   ├── outputs.tf              ← Used by deploy.sh and setup-github.sh
│   └── terraform.tfvars.example
│
├── app-repo/                   ← Push this as a GitHub repo
│   ├── .github/workflows/
│   │   └── ci.yml              ← CI: test → build → push ECR → update manifest
│   ├── .dockerignore
│   ├── Dockerfile              ← Multi-stage, non-root, no ARG mismatch
│   ├── scripts/
│   │   └── update-image-tag.sh ← yq-based YAML update (precise, safe)
│   └── src/
│       ├── app.py              ← Flask application
│       ├── requirements.txt
│       └── tests/
│           └── test_app.py     ← pytest unit tests (CI gated)
│
├── gitops-repo/                ← Push this as a separate GitHub repo
│   ├── apps/myapp/
│   │   ├── namespace.yaml      ← dev namespace
│   │   ├── deployment.yaml     ← image updated by CI (all crash fixes applied)
│   │   ├── service.yaml        ← ClusterIP
│   │   └── pdb.yaml            ← minAvailable=1 (zero-downtime)
│   └── argocd/
│       ├── appproject.yaml     ← Scoped project (dev namespace only)
│       └── application.yaml    ← ArgoCD Application CR (envsubst template)
│
└── scripts/                    ← Operational scripts
    ├── bootstrap.sh            ← Creates S3 + DynamoDB for Terraform state
    ├── deploy.sh               ← FULL automation (run this once)
    ├── setup-github.sh         ← Creates repos + sets Actions secrets
    ├── rollback.sh             ← Git-based rollback
    └── teardown.sh             ← Destroys everything
```

---

## Prerequisites

Install all tools before running anything:

| Tool | Min Version | Install |
|------|------------|---------|
| AWS CLI | v2.x | https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html |
| Terraform | v1.10+ | https://developer.hashicorp.com/terraform/downloads |
| kubectl | v1.31+ | https://kubernetes.io/docs/tasks/tools/ |
| Helm | v3.16+ | https://helm.sh/docs/intro/install/ |
| git | v2.x | pre-installed on most systems |
| curl | any | pre-installed on most systems |
| envsubst | any | `apt install gettext` / `brew install gettext` |
| GitHub CLI `gh` | v2.x | https://cli.github.com (for setup-github.sh only) |

**AWS Permissions** (your IAM user/role must have):
- `AmazonEKSFullAccess`
- `AmazonEC2FullAccess`
- `IAMFullAccess`
- `AmazonECRFullAccess`
- `AmazonVPCFullAccess`
- `AWSKeyManagementServicePowerUser`
- `AmazonDynamoDBFullAccess`
- `AmazonS3FullAccess`

---

## Step-by-Step Execution

### Step 1 — Configure

```bash
# Clone or unzip the project
cd gitops-eks-argocd

# Copy and edit the config file (the ONLY manual input required)
cp config.env.example config.env
```

Edit `config.env` — fill in these required values:
```bash
GH_ORG=your-actual-github-username-or-org
GITHUB_PAT=ghp_xxxxxxxxxxxxxxxxxxxx   # See below for how to create this
```

**Creating the GitHub PAT:**
1. Go to https://github.com/settings/personal-access-tokens/new
2. Set name: `gitops-eks-pat`
3. Expiration: 90 days (or custom)
4. Repository access: **All repositories** (or select app-repo + gitops-repo after creating them)
5. Permissions: `Contents: Read and write`
6. Click **Generate token** → copy it into `config.env`

All other values in `config.env` have working defaults.

---

### Step 2 — Configure AWS CLI

```bash
aws configure
# Enter: Access Key ID, Secret Access Key, Region (us-east-1), Output (json)

# Verify it works:
aws sts get-caller-identity
```

Expected output:
```json
{
  "UserId": "AIDAXXXXXXXXXXXXXXXXX",
  "Account": "123456789012",
  "Arn": "arn:aws:iam::123456789012:user/your-user"
}
```

---

### Step 3 — Run deploy.sh (Full Infrastructure + ArgoCD)

```bash
chmod +x scripts/*.sh app-repo/scripts/*.sh
./scripts/deploy.sh
```

**What happens automatically (takes ~20-25 minutes):**

| Step | What Happens | Duration |
|------|-------------|---------|
| Bootstrap | Creates S3 bucket + DynamoDB for Terraform state | ~30s |
| Terraform init | Downloads providers, connects to S3 backend | ~30s |
| Terraform validate | Validates all HCL syntax | ~5s |
| Terraform plan | Shows exactly what will be created | ~30s |
| Terraform apply | Creates VPC, EKS, ECR, IAM, KMS, SGs, NATs | ~15-18 min |
| kubectl config | Downloads EKS kubeconfig | ~10s |
| Wait for nodes | Polls until all EKS nodes are Ready | ~2-3 min |
| ArgoCD install | Applies ArgoCD manifests to EKS | ~1-2 min |
| ArgoCD config | Creates repo secret, AppProject, Application | ~10s |
| Summary | Prints credentials and next steps | — |

**Expected output (end):**
```
════════════════════════════════════════
 STEP 10/10 — Deployment Summary
════════════════════════════════════════
  EKS Cluster   : gitops-eks-cluster
  ECR Repo      : 123456789.dkr.ecr.us-east-1.amazonaws.com/gitops-eks/myapp
  GitOps Repo   : https://github.com/your-org/gitops-repo.git
  ArgoCD App    : myapp (namespace: dev)

  Next Steps:
  1. Run: ./scripts/setup-github.sh
```

---

### Step 4 — Setup GitHub (Repositories + Secrets)

```bash
# Authenticate GitHub CLI (one-time)
gh auth login
# Choose: GitHub.com → HTTPS → authenticate with token → paste your PAT

# Run setup
./scripts/setup-github.sh
```

**What happens automatically:**
1. Creates `app-repo` on GitHub (private)
2. Creates `gitops-repo` on GitHub (private)
3. Pushes all code to both repos
4. Sets 5 GitHub Actions Variables on `app-repo`:
   - `AWS_REGION`, `AWS_ROLE_ARN`, `ECR_REPOSITORY`, `GH_ORG`, `GITOPS_REPO`
5. Sets 1 GitHub Actions Secret:
   - `GITOPS_PAT`

---

### Step 5 — Trigger First CI Run

```bash
# Make a change and push to trigger CI
cd /tmp
git clone https://github.com/YOUR_ORG/app-repo.git
cd app-repo
echo "# initial deployment trigger" >> src/app.py
git add . && git commit -m "chore: trigger first CI pipeline run"
git push origin main
```

**Watch the pipeline:**
- GitHub → app-repo → Actions tab → watch CI run (~3-5 min)

**Watch ArgoCD sync:**
```bash
kubectl port-forward svc/argocd-server -n argocd 8080:443 &
# Open https://localhost:8080
# Username: admin
# Password: cat .argocd-credentials
```

**Verify deployment:**
```bash
kubectl get pods -n dev
# Expected:
# NAME                     READY   STATUS    RESTARTS   AGE
# myapp-7d9f8c-abc12       1/1     Running   0          2m
# myapp-7d9f8c-def34       1/1     Running   0          2m

kubectl describe deployment myapp -n dev | grep Image
# Expected:
# Image: 123456789.dkr.ecr.us-east-1.amazonaws.com/gitops-eks/myapp:sha-<commit>

kubectl get application myapp -n argocd
# Expected: STATUS=Synced  HEALTH=Healthy
```

---

## CI Pipeline — How It Works

```
Push to main (app-repo)
        │
        ▼
┌───────────────────────────────────────────────────────┐
│ Job 1: test                                           │
│ ─────────────────────────────────────────────────────│
│  1. Checkout app-repo                                 │
│  2. Setup Python 3.12 (with pip cache)                │
│  3. pip install -r src/requirements.txt               │
│  4. pytest src/tests/ -v --tb=short                   │
│                                                       │
│  ❌ Tests fail → pipeline STOPS, nothing deployed     │
│  ✅ Tests pass → Job 2 begins                         │
└───────────────────────────────────────────────────────┘
        │ (on success only)
        ▼
┌───────────────────────────────────────────────────────┐
│ Job 2: build-push-update                              │
│ ─────────────────────────────────────────────────────│
│  1. Checkout app-repo                                 │
│  2. AWS OIDC → assume IAM role (no static keys)       │
│  3. ECR login                                         │
│  4. docker build → tag sha-<git-sha>                  │
│  5. docker push → ECR (IMMUTABLE tag)                 │
│  6. Checkout gitops-repo (using GITOPS_PAT)           │
│  7. yq → update image in deployment.yaml             │
│  8. git commit + push (rebase-retry loop)             │
└───────────────────────────────────────────────────────┘
```

**Concurrency:** Only one CI run executes at a time for `main`. If two commits
push simultaneously, the second queues and runs after the first finishes.
This prevents the race condition where two pushes to gitops-repo conflict.

---

## ArgoCD — How It Works

```
ArgoCD polls gitops-repo every 3 minutes
        │
        ├── No diff? → Do nothing
        │
        └── Diff detected (e.g. image tag changed)?
                │
                ▼
        Compare cluster state vs Git state
                │
                ├── Resources missing? → kubectl apply (create them)
                ├── Resources different? → kubectl apply (update them)
                ├── Resources deleted in Git? → kubectl delete (prune)
                │
                ▼
        Rolling update begins in 'dev' namespace:
          - New pod starts (with new image)
          - startupProbe: waits up to 150s for app to start
          - readinessProbe: waits until pod can serve traffic
          - Old pod terminated (maxUnavailable: 0 — zero downtime)
          - Repeat for second replica
                │
                ▼
        Application becomes: Synced + Healthy ✅

selfHeal:
  If someone runs 'kubectl set image ...' manually →
  ArgoCD detects drift → reverts to Git state within 3 min

prune:
  If a file is deleted from gitops-repo/apps/myapp/ →
  ArgoCD deletes the corresponding K8s resource
```

---

## Rollback Guide

### Instant Rollback — One Command

```bash
# Roll back the latest deployment
./scripts/rollback.sh

# Roll back the last 2 deployments
./scripts/rollback.sh --steps 2

# Roll back to a specific git commit
./scripts/rollback.sh --commit abc1234def

# Preview what would be reverted (no changes pushed)
./scripts/rollback.sh --dry-run
```

**What the script does:**
1. Clones `gitops-repo` to a temp directory
2. Finds the previous deployment commit(s) in `deployment.yaml` history
3. Runs `git revert` (preserves full audit trail)
4. Pushes to `gitops-repo/main`
5. Waits for ArgoCD to confirm `Synced + Healthy`

**Manual rollback (alternative):**
```bash
# Clone gitops-repo
git clone https://github.com/YOUR_ORG/gitops-repo.git
cd gitops-repo

# Show deployment history
git log --oneline -- apps/myapp/deployment.yaml

# Revert the last commit
git revert HEAD --no-edit
git push origin main

# ArgoCD detects the change automatically — no kubectl needed
```

---

## Teardown

```bash
# Destroys ALL resources (EKS, ECR, VPC, ArgoCD, S3, DynamoDB)
./scripts/teardown.sh

# Skip confirmation prompt
./scripts/teardown.sh --force
```

**Teardown order:**
1. ArgoCD Application deleted (cascade-deletes `dev` namespace resources)
2. ArgoCD AppProject deleted
3. ArgoCD uninstalled from EKS
4. `terraform destroy` (all AWS resources)
5. S3 state bucket emptied and deleted
6. DynamoDB lock table deleted

> ⚠️ KMS key deletion is scheduled with a 30-day window (AWS minimum).
> The key will be permanently deleted 30 days after teardown.

---

## Troubleshooting

### Pods in CrashLoopBackOff
```bash
kubectl describe pod <pod-name> -n dev
kubectl logs <pod-name> -n dev --previous
```
Common cause: image not yet pushed (deployment.yaml still has `PLACEHOLDER_IMAGE`).
Run CI first: trigger the pipeline, wait for it to complete.

### ArgoCD Application stuck in "Unknown" state
```bash
kubectl describe application myapp -n argocd
# Look for: ComparisonError or ConnectionError
```
Usually means the gitops-repo URL is wrong or the PAT expired.
Fix: `kubectl edit secret argocd-gitops-repo-secret -n argocd` → update password.

### terraform apply fails on EKS node group
```bash
# Check the exact error:
cd terraform && terraform apply
# Common: KMS key not yet propagated → wait 60s and retry
```

### CI pipeline fails at "Push to gitops-repo"
Usually a PAT permission issue. Verify:
- PAT has `Contents: Read and write` on `gitops-repo`
- PAT is not expired
- Re-run: `gh secret set GITOPS_PAT --repo YOUR_ORG/app-repo`

### EKS nodes not joining the cluster
```bash
kubectl get nodes
# If empty after 5 min:
aws eks describe-nodegroup \
  --cluster-name gitops-eks-cluster \
  --nodegroup-name gitops-eks-node-group
# Look for: ACTIVE status and node count
```

---

## Audit Fixes Applied

All issues from the production audit report have been resolved:

| Severity | ID | Fix |
|----------|----|-----|
| 🔴 Critical | C-01 | Remote S3 backend + DynamoDB lock (`backend.tf` + `bootstrap.sh`) |
| 🔴 Critical | C-02 | `emptyDir` volume added for `/tmp` (gunicorn crash fixed) |
| 🔴 Critical | C-03 | Invalid `fieldRef: metadata.labels['app']` replaced with `value:` |
| 🔴 Critical | C-04 | ArgoCD `repoURL` uses `envsubst` — no literal placeholder |
| 🔴 Critical | C-05 | `--cache-from :latest` removed (ECR is IMMUTABLE — `:latest` never exists) |
| 🔴 Critical | C-06 | `--build-arg APP_VERSION` removed (no `ARG` in Dockerfile) |
| 🟠 High | H-01 | `ami_type` changed to `AL2023_x86_64_STANDARD` (AL2 is EOL) |
| 🟠 High | H-02 | `public_access_cidrs` variable added (restrict EKS API endpoint) |
| 🟠 High | H-03 | One NAT gateway + route table per AZ (AZ-failure resilience) |
| 🟠 High | H-04 | Explicit `aws_security_group` resources for cluster and nodes |
| 🟠 High | H-05 | `pdb.yaml` added (`minAvailable: 1` — zero-downtime during drains) |
| 🟠 High | H-06 | `whenUnsatisfiable: ScheduleAnyway` (was `DoNotSchedule` — deadlocked rolling updates) |
| 🟠 High | H-07 | `test` job added to CI — build blocked until pytest passes |
| 🟠 High | H-08 | Dead variable `github_gitops_repo` removed from `variables.tf` |
| 🟠 High | H-09 | `force_detach_policies = true` on all IAM roles |
| 🟠 High | H-10 | `GITHUB_ORG` → `GH_ORG` (avoids reserved `GITHUB_` prefix) |
| 🟡 Medium | M-02 | Dedicated `AppProject` replaces insecure `default` project |
| 🟡 Medium | M-03 | `startupProbe` added (separate startup from health check time) |
| 🟡 Medium | M-04 | Variable validation blocks in `variables.tf` |
| 🟡 Medium | M-05 | Rebase-retry loop in CI push step (race condition fix) |
| 🟡 Medium | M-06 | `runs-on: ubuntu-24.04` (pinned, not `ubuntu-latest`) |
| 🟡 Medium | M-07 | `sed` replaced with `yq` in `update-image-tag.sh` |
| 🟡 Medium | M-08 | `trap EXIT` added for temp file cleanup in script |
| 🟡 Medium | M-09 | ECR push role: `BatchGetImage` + `GetDownloadUrlForLayer` removed |
| 🟡 Medium | M-10 | `.gitignore`, `terraform.tfvars.example`, `config.env.example` added |
| 🟡 Medium | M-11 | `.dockerignore` added to `app-repo/` |
| ➕ Added | — | VPC Flow Logs (`aws_flow_log` resource) |
| ➕ Added | — | IMDSv2 enforcement via launch template |
| ➕ Added | — | KMS key deletion window increased from 7 → 30 days |
| ➕ Added | — | `concurrency` group in CI (serialize runs, no parallel conflicts) |
| ➕ Added | — | `timeout-minutes` on all CI jobs |
| ➕ Added | — | `pip cache` in CI (faster test runs) |
| ➕ Added | — | `pdb.yaml` PodDisruptionBudget manifest |
| ➕ Added | — | `bootstrap.sh` — automated S3+DynamoDB creation |
| ➕ Added | — | `setup-github.sh` — automated GitHub repos + secrets |
| ➕ Added | — | `teardown.sh` — complete infrastructure cleanup |
| ➕ Added | — | `rollback.sh` — Git-based rollback with ArgoCD sync wait |
