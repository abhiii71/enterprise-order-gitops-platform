# Enterprise Order GitOps Platform — A–Z DevOps Reference

An end-to-end, learning-first **DevOps, GitOps, DevSecOps, and Cloud-Native** platform built to run **locally right now** (Docker Compose or Kind Kubernetes) and deploy cleanly to **AWS EKS** later with zero architecture rewrites.

> **New to this codebase?** Read the [Application Deep-Dive Guide (`app/README.md`)](app/README.md) for a step-by-step explanation of `orders-web`, `orders-api`, `inventory-worker`, PostgreSQL tables, Redis caching, Docker hardening, and image tagging (`v1.0.0` vs real `sha-<commit>` vs `:latest`).
> **Region note:** Terraform `.tfvars` default to `ap-south-1` (Mumbai) for low latency in India. Override `region` in `infra/terraform/envs/*.tfvars` (e.g., `us-east-1`) if you deploy elsewhere.
> **No Azure dependencies:** This repository uses vendor-neutral containers/Kubernetes locally and AWS-native services (`VPC`, `EKS`, `ECR`, `RDS`, `ElastiCache`, `Secrets Manager`, `ALB`, `ACM`, `IAM OIDC`, `S3`, `CloudWatch`, `Budgets`) in Terraform.

---

## Table of Contents

1. [Architecture Diagrams](#1-architecture-diagrams)
2. [A–Z DevOps Learning Map (What, Why & Where)](#2-az-devops-learning-map-what-why--where)
3. [Repository Structure](#3-repository-structure)
4. [Quick Start: Run Locally (Docker Compose)](#4-quick-start-run-locally-docker-compose)
5. [Run Locally on Kubernetes (Kind + Optional Argo CD)](#5-run-locally-on-kubernetes-kind--optional-argo-cd)
6. [Smooth Deployment Runbook: Local -> AWS (All Future Changes Checklist)](#6-smooth-deployment-runbook-local---aws-all-future-changes-checklist)
7. [Application Services, Data Model & Resilience](#7-application-services-data-model--resilience)
8. [CI/CD, Supply-Chain Security & Policy Guardrails](#8-cicd-supply-chain-security--policy-guardrails)
9. [Observability, Chaos Drills & Incident Runbooks](#9-observability-chaos-drills--incident-runbooks)
10. [Automation Scripts Cheat Sheet](#10-automation-scripts-cheat-sheet)
11. [Troubleshooting & Interview Q&A](#11-troubleshooting--interview-qa)

---

## 1. Architecture Diagrams

### Big Picture: Code -> CI/CD -> GitOps -> Runtime

```mermaid
flowchart LR
    subgraph CI["1. CI/CD & DevSecOps (GitHub Actions)"]
        A["PR / Push / Tag"] --> B["Shell/Python Syntax + Gitleaks + Semgrep"]
        B --> C["Terraform fmt/validate + Kustomize + OPA Conftest"]
        C --> D["Docker Build (api, worker, web; immutable tag)"]
        D --> E["Syft CycloneDX SBOM -> Dependency-Track"]
        D --> F["Trivy CRITICAL Gate -> Push to Amazon ECR"]
        F --> G["Commit newName + newTag to dev overlay"]
    end

    subgraph GitOps["2. GitOps Control Plane (Argo CD)"]
        G --> H["AppProject + Applications (local/dev/staging/prod)"]
        H --> W0["Wave -1: SA/RBAC, SecretStore, Quota, NetPol"]
        W0 --> W1["Wave 0: ExternalSecret, ConfigMap, db-migrations-sql, PDB"]
        W1 --> W2["Wave 1: Sync Hook db-migrate Job"]
        W2 --> W3["Wave 2: orders-api, inventory-worker, orders-web"]
        W3 --> W4["Wave 3: HPA (ignored by Argo diff), Ingress"]
        H -. "selfHeal: true" .-> Runtime
    end

    subgraph Runtime["3. Runtime (Compose / Kind -> AWS EKS)"]
        UI["orders-web (nginx :8080, proxies /api/*)"] --> API["orders-api (FastAPI :8000)"]
        API -- "TX: order + outbox + idempotency" --> PG[("PostgreSQL 16")]
        API -. "best-effort cache" .-> RD[("Redis 7")]
        WK["inventory-worker (SKIP LOCKED + Savepoint + DLQ)"] <--> PG
        WK -. "invalidate cache" .-> RD
    end

    subgraph Ops["4. Observability & Security"]
        API --> M["/metrics + JSON logs (correlation_id)"]
        WK --> M
        M --> PM["Prometheus (:9090) -> Grafana (:3000)"]
        DT["Dependency-Track (:8082, security profile)"]
    end
```

### Order Lifecycle & Transactional Outbox Pattern

```mermaid
sequenceDiagram
    participant U as Browser / Client
    participant W as orders-web (nginx)
    participant A as orders-api (FastAPI)
    participant P as PostgreSQL 16
    participant R as Redis 7
    participant K as inventory-worker

    U->>W: POST /api/v1/orders (Idempotency-Key)
    W->>A: Proxy POST /v1/orders (strips /api, sets X-Request-ID)
    A->>P: BEGIN TX: check idempotency_keys
    alt Duplicate key + matching body hash
        P-->>A: Return stored response_body
        A-->>U: 201 Created (safe replay)
    else New order
        A->>P: INSERT orders (PENDING) + outbox_events (NEW) + idempotency_keys
        A->>P: COMMIT TX
        A->>R: SET order:{id} (best-effort, TTL 60s)
        A-->>U: 201 Created (PENDING + correlation_id)
    end
    K->>P: SELECT ... FROM outbox_events FOR UPDATE SKIP LOCKED
    Note over K,P: Nested savepoint (conn.transaction()) isolates poison events
    alt Stock available
        K->>P: Decrement inventory_items + orders=CONFIRMED + outbox=COMPLETED
    else Out of stock
        K->>P: orders=REJECTED + outbox=COMPLETED
    else Unexpected error / bad JSON
        K->>P: Rollback savepoint -> RETRY (backoff) or DEAD_LETTER (after 3 tries)
    end
    K->>R: DELETE order:{id}
    U->>W: Poll GET /api/v1/orders/{id} -> sees CONFIRMED
```

### AWS Target Architecture (Terraform in `infra/terraform/`)

```mermaid
flowchart TB
    User["HTTPS Users"] --> ACM["ACM TLS Certificate"] --> ALB["AWS ALB (Load Balancer Controller)"]
    ALB --> EKS["Amazon EKS (Private App Subnets, KMS secrets, IMDSv2)"]
    subgraph VPC["VPC (2 AZs: Public, Private App, Private DB)"]
        EKS --> RDS[("RDS PostgreSQL 16 (Private, Encrypted, Multi-AZ prod)")]
        EKS --> Redis[("ElastiCache Redis 7 (TLS, Auth Token, Multi-AZ prod)")]
    end
    SM["AWS Secrets Manager"] --> ESO["External Secrets Operator (IRSA)"] --> EKS
    GHA["GitHub Actions (OIDC, zero static keys)"] --> ECR["Amazon ECR (Immutable tags, Scan on push)"]
    ECR --> EKS
    EKS --> CW["CloudWatch Logs (14d non-prod / 30d prod)"]
    TF["Terraform Remote State (S3 + locking)"] -. manages .-> VPC
    Budgets["AWS Budgets (80% spend alert)"] -. monitors .-> VPC
```

---

## 2. A–Z DevOps Learning Map (What, Why & Where)

Use this table as your study checklist — every core DevOps concept maps to real code in this repo:

| Concept | Tool / Pattern | Why We Use It (Trade-Offs) | Where to Read It |
| --- | --- | --- | --- |
| **Containerization** | Multi-stage Dockerfiles (`python:3.12-slim`, `nginx-unprivileged:alpine-slim`) | Smaller images, zero Trivy CRITICAL CVEs, non-root UID (`10001` / `101`), `readOnlyRootFilesystem`, dropped Linux caps. | `app/*/Dockerfile` |
| **Local Orchestration** | Docker Compose v2/v5 profiles + healthchecks | One-command local parity (Postgres, Redis, auto-migration, API, worker, web, Prometheus, Grafana, optional Dependency-Track). | `docker-compose.yml` |
| **Reverse Proxy & CORS** | `nginx` in `orders-web` (`/api/*` -> `orders-api:8000/`) | Same-origin API calls eliminate hardcoded `localhost` URLs and CORS errors across Compose, Kind, and AWS ALB. | `app/orders-web/nginx.conf` |
| **Database Reliability** | Transactional Outbox + `FOR UPDATE SKIP LOCKED` + Savepoints | Guarantees no lost events between DB write and async processing; safe horizontal worker scaling; poison-payload isolation prevents head-of-line blocking. | `app/inventory-worker/src/worker.py` |
| **Idempotency** | `Idempotency-Key` + SHA-256 request hash | Safe client retries on flaky networks; returns `409 Conflict` if same key is reused with a different payload. | `app/orders-api/src/main.py` |
| **Zero-Downtime Migrations** | Expand-and-Contract SQL + `Sync` Wave `1` Job | Nullable columns let `v1` and `v2` run simultaneously during rolling deploys and instant rollbacks. Uses `hook: Sync` at wave `1` (not `PreSync`) so `sa-platform-workload`, `ExternalSecret`, and `db-migrations-sql` exist before the Job starts on fresh namespaces. | `db/migrations/`, `deploy/kustomize/base/migration-job.yaml` |
| **Resilience** | Retries w/ exponential backoff + jitter, Circuit Breaker | Absorbs transient blips without thundering herds; fails fast (`503`) during sustained DB outages. | `app/orders-api/src/main.py` |
| **Probes & Graceful Shutdown** | `/healthz` vs `/readyz` + Uvicorn native `SIGTERM` + `preStop` | `/healthz` keeps pods alive during brief DB blips; `/readyz` strictly fails (`503`) when DB/Redis is missing; letting Uvicorn handle `SIGTERM` drains in-flight requests cleanly. | `app/orders-api/src/main.py`, `deploy/kustomize/base/orders-api-deployment.yaml` |
| **Observability** | Structured JSON logs (`correlation_id`), RED `/metrics`, Prometheus, Grafana | Trace any order from HTTP request through worker DB update; auto-provisioned RED dashboard opens ready to use. | `deploy/observability/` |
| **Infrastructure as Code** | Modular Terraform (`network`, `cluster`, `database`, `registry_storage`, `security_identity`, `observability`) | Repeatable AWS infrastructure across `dev`/`staging`/`prod` with cost-saving non-prod defaults (single NAT, Spot nodes, 14d logs). | `infra/terraform/` |
| **Secrets Management** | AWS Secrets Manager + External Secrets Operator (ESO) | Git never contains live passwords; Argo CD syncs `ExternalSecret` CRs instead of overwriting plaintext `Secret`s. | `deploy/kustomize/components/external-secrets/` |
| **Identity & Access** | IRSA (EKS OIDC) + GitHub Actions OIDC | Zero long-lived AWS access keys stored in GitHub or Kubernetes Pods; short-lived scoped STS tokens only. | `infra/terraform/modules/security_identity/` |
| **Configuration Management** | Kustomize `base` + `components` + `overlays` | DRY manifests; swaps local Postgres/Redis/Secret (`overlays/local`) for AWS Secrets Manager (`overlays/dev,staging,prod`). | `deploy/kustomize/` |
| **GitOps** | Argo CD (`AppProject`, `Application`, Sync Waves, `ignoreDifferences`) | Git is the single source of truth; `selfHeal: true` fixes drift; `RespectIgnoreDifferences` prevents fighting HPA over replica counts. | `gitops/argocd/` |
| **Policy as Code** | OPA/Conftest (CI shift-left) + Kyverno (runtime admission) | Blocks `:latest`, privileged pods, root users, missing resource limits, and missing FinOps tags both before merge and inside the cluster. | `deploy/policies/`, `infra/terraform/policies/` |
| **Supply-Chain Security** | Gitleaks + Semgrep + Syft CycloneDX SBOM + Trivy + Dependency-Track | Catches leaked secrets, code flaws, and `CRITICAL` image CVEs at build time; tracks post-deploy CVEs via SBOMs. | `.github/workflows/ci-cd-devsecops-gitops.yml` |
| **FinOps** | Mandatory tags/labels, Spot vs On-Demand, ECR lifecycle, AWS Budgets | Attribute every rupee/dollar to `cost_center`/`environment`, prune stale images, and alert at 80% monthly spend. | `docs/finops-governance.md` |
| **Incident Readiness** | Chaos drills, redacted diagnostics bundle, SRE runbooks | Practice failure before production; collect logs safely without leaking passwords, JSON secrets, DB URLs, or Bearer tokens. | `scripts/chaos-drill.sh`, `scripts/collect-diagnostics.sh`, `docs/runbooks/` |

---

## 3. Repository Structure

```text
enterprise-order-gitops-platform/
├── README.md                              # This A–Z reference guide
├── .env.example                           # Safe local environment defaults
├── .gitleaks.toml                         # Secret-scanning rules
├── docker-compose.yml                     # Full local stack + optional security profile
├── .github/workflows/
│   └── ci-cd-devsecops-gitops.yml         # Validated CI/CD pipeline (OIDC -> ECR -> GitOps commit)
├── app/
│   ├── README.md                          # Detailed application guide (what, why & how it works)
│   ├── orders-api/                        # FastAPI API (JSON logs, correlation_id, /readyz, CB)
│   ├── inventory-worker/                  # Async outbox worker (savepoint, retry, DLQ)
│   └── orders-web/                        # Non-root nginx UI + /api/* reverse proxy
├── db/
│   ├── init/01-create-dtrack-db.sh        # Idempotent dtrack DB init for Postgres
│   └── migrations/                        # Expand-and-contract SQL migrations
├── infra/terraform/
│   ├── versions.tf / main.tf / variables.tf / outputs.tf
│   ├── envs/{dev,staging,prod}.tfvars     # AWS environment overrides (ap-south-1)
│   ├── policies/terraform_guardrails.rego # Real AWS tags/encryption/immutability checks
│   └── modules/
│       ├── network/                       # VPC, public/private-app/private-db subnets, NAT
│       ├── cluster/                       # EKS, KMS secrets, IMDSv2 nodes, OIDC provider
│       ├── database/                      # Private RDS Postgres 16 + ElastiCache Redis 7 + Secret
│       ├── registry_storage/              # Immutable ECR repos + encrypted S3 SBOM bucket
│       ├── security_identity/             # IRSA (ALB Controller, ESO) + GitHub OIDC role
│       └── observability/                 # CloudWatch log group, SNS topic, AWS Budget
├── deploy/
│   ├── kustomize/
│   │   ├── base/                          # Shared workloads, nginx web, migrate Job, Ingress, NetPol
│   │   ├── components/
│   │   │   ├── local-data-layer/          # Self-contained Postgres + Redis + Secret for Kind
│   │   │   └── external-secrets/          # AWS Secrets Manager SecretStore + ExternalSecret
│   │   └── overlays/{local,dev,staging,prod}/
│   ├── observability/
│   │   ├── prometheus.yml
│   │   ├── grafana-dashboard.json
│   │   ├── grafana/provisioning/          # Auto-provisioned Prometheus datasource & RED dashboard
│   │   └── servicemonitor-alerts.yaml
│   └── policies/
│       ├── k8s_guardrails.rego            # Conftest OPA rules (run with --all-namespaces)
│       └── kyverno-clusterpolicies.yaml   # Matching runtime admission rules
├── gitops/argocd/                         # AppProject + local/dev/staging/prod Applications
├── scripts/                               # Validated automation scripts
└── docs/                                  # Architecture, FinOps, v2 demo, 4 full SRE runbooks
```

---

## 4. Quick Start: Run Locally (Docker Compose)

Docker Compose runs the **entire stack automatically** (Postgres, Redis, one-shot SQL migrations, `orders-api`, `inventory-worker`, `orders-web`, Prometheus, and pre-provisioned Grafana):

```bash
chmod +x scripts/*.sh

# 1. Run static validation across all scripts, Python, Terraform, Kustomize & Compose
./scripts/validate-all.sh

# 2. Build and start the full local stack (migrations run automatically!)
./scripts/bootstrap-local.sh

# 3. Verify end-to-end: /healthz, /readyz, Idempotency-Key, worker -> CONFIRMED, web proxy
./scripts/smoke-test.sh
```

Open in your browser:
- **Order Platform UI (`orders-web`):** `http://127.0.0.1:3001` *(submit an order and watch status flip `PENDING` -> `CONFIRMED`!)*
- **API Health / Ready / Metrics:** `http://127.0.0.1:8000/healthz` | `/readyz` | `/metrics`
- **Prometheus:** `http://127.0.0.1:9090`
- **Grafana:** `http://127.0.0.1:3000` (`admin` / `admin_local_change_me`) — *Platform -> RED Metrics dashboard is auto-loaded!*

Optional **OWASP Dependency-Track** (`dtrack` database is auto-created by `dtrack-init`):
```bash
./scripts/bootstrap-local.sh --with-security
# UI: http://127.0.0.1:8082  |  API: http://127.0.0.1:8081
```

---

## 5. Run Locally on Kubernetes (Kind + Optional Argo CD)

The `local` Kustomize overlay includes a **real in-cluster PostgreSQL StatefulSet, Redis Deployment, local Secret, `db-migrate` Job, `orders-web`, `orders-api`, and `inventory-worker`**.

```bash
# Create Kind cluster, install Argo CD, build & load images, and deploy self-contained local overlay:
./scripts/bootstrap-cluster.sh --local-only

# Verify pods & migration Job:
kubectl get pods,jobs,svc -n platform-local

# Test via port-forward (no Ingress controller required):
kubectl port-forward -n platform-local svc/orders-web 3001:8080
# Open http://127.0.0.1:3001
```

To install Argo CD **and** apply `gitops/argocd/` (`AppProject` + `Application` manifests) against your pushed GitHub repository:
```bash
./scripts/bootstrap-cluster.sh
kubectl get applications -n argocd
```

---

## 6. Smooth Deployment Runbook: Local -> AWS (All Future Changes Checklist)

Follow this step-by-step runbook whenever you are ready to deploy smoothly to AWS. Every placeholder, optional change, and post-deploy check is listed in order so nothing is forgotten.

### Step 0: Decide & Apply Pre-Deployment Config Changes

Check each item below before running `terraform apply`:

| Item | Current Default | What to Change Later (and Exact File) |
| --- | --- | --- |
| **Shared ECR repo (recommended)** | Per-env repo: `${var.name_prefix}/${each.key}` (e.g., `...-dev/orders-api`) | For one shared registry across `dev`, `staging`, and `prod` (so all 3 pull the *exact same* immutable image digest), change `name` to `"${var.project_name}/${each.key}"` in `infra/terraform/modules/registry_storage/main.tf` and set GitHub variable `ECR_REPO_PREFIX=enterprise-order-gitops-platform`. *(Otherwise keep `dev`'s repo as the source and ensure `staging`/`prod` EKS node roles can pull from it.)* |
| **AWS Region** | `ap-south-1` (Mumbai) | If deploying elsewhere (e.g., `us-east-1`), update `region` in `infra/terraform/envs/{dev,staging,prod}.tfvars`, `infra/terraform/versions.tf` (backend block), `deploy/kustomize/components/external-secrets/external-secret.yaml`, and GitHub variable `AWS_REGION`. |
| **Domain & ACM TLS** | `orders.example.com` (commented cert ARN) | Update `hosts` / `host` and uncomment `alb.ingress.kubernetes.io/certificate-arn` in `deploy/kustomize/base/ingress.yaml` (or per-env patches) with your real ACM certificate ARN. |
| **Browser CORS origins** | `https://*.orders.example.com` | Update `CORS_ALLOW_ORIGINS` in `deploy/kustomize/base/configmap-secret.yaml` and `deploy/kustomize/overlays/{dev,staging,prod}/patch-replicas.yaml`. |
| **Budget alert email** | `alerts@example.com` | Pass `-var="budget_alert_email=you@domain.com"` (or set in `.tfvars`). |
| **Existing GitHub OIDC provider** | `enable_github_oidc_provider = true` | Set `enable_github_oidc_provider = false` if your AWS account already has an OIDC provider for `https://token.actions.githubusercontent.com`. |
| **If you fork this repo** | `abhiii71/enterprise-order-gitops-platform` | Update `github_repo` in `infra/terraform/variables.tf`, `repoURL`/`sourceRepos` in `gitops/argocd/*.yaml`, and `DEFAULT_REGISTRY` in `.github/workflows/ci-cd-devsecops-gitops.yml`. |
| **Optional: Registry before AWS** | Local builds only (no push) | Local Compose (`bootstrap-local.sh`) and Kind (`bootstrap-cluster.sh --local-only`) do **not** need Docker Hub. If you want CI to push images *before* AWS exists, push to **GHCR** (`ghcr.io/abhiii71/...`, built into GitHub) or add a **Docker Hub** login step (`DOCKERHUB_USERNAME` / `DOCKERHUB_TOKEN`). When moving to AWS, CI pushes to **AWS ECR** *(not ACR — ACR is Azure)*. |

> **Why does CI only auto-update `dev`?**
> Progressive promotion: push to `main` builds **once** (immutable `v1.0.0-sha-<real-12-char-sha>`), scans, pushes, and auto-deploys to `dev`. You then promote that **exact same tested image tag** (never rebuild!) to `staging` and then `prod` (Step 7 below).

---

### Step 1: Validate, Commit & Push Your Clean Baseline
```bash
./scripts/validate-all.sh
git status
git add .
git commit -m "fix: complete local stack, AWS Terraform, CI/CD, policies, and docs"
git push origin main
```

### Step 2: Create Terraform Remote State Bucket (One-Time)
```bash
AWS_REGION=ap-south-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET="enterprise-order-gitops-tfstate-${ACCOUNT_ID}"

aws s3api create-bucket \
  --bucket "${BUCKET}" \
  --region "${AWS_REGION}" \
  --create-bucket-configuration LocationConstraint="${AWS_REGION}"
aws s3api put-bucket-versioning --bucket "${BUCKET}" --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "${BUCKET}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-public-access-block --bucket "${BUCKET}" \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
```
*(Skip `--create-bucket-configuration` if `AWS_REGION=us-east-1`.)*
Uncomment the `backend "s3"` block in `infra/terraform/versions.tf` and set `bucket = "${BUCKET}"`.

### Step 3: Provision AWS Infrastructure with Terraform
Use a **separate state key per environment** so `dev`, `staging`, and `prod` never collide:
```bash
cd infra/terraform
terraform init -backend-config="key=platform/dev/terraform.tfstate"
terraform plan  -var-file=envs/dev.tfvars -var="budget_alert_email=you@domain.com" -out=tfplan.out
terraform apply tfplan.out
terraform output
```
Save these outputs (you need them in Steps 4–5):
- `eks_cluster_name`
- `ecr_repository_urls`
- `alb_controller_role_arn`
- `external_secrets_role_arn`
- `github_actions_role_arn`
- `runtime_secret_arn`

Repeat later for `staging` (`-backend-config="key=platform/staging/terraform.tfstate"`, `envs/staging.tfvars`) and `prod` (`-backend-config="key=platform/prod/terraform.tfstate"`, `envs/prod.tfvars`).

### Step 4: Connect `kubectl` & Install EKS Add-Ons
```bash
ENV=dev
aws eks update-kubeconfig --region ap-south-1 --name "enterprise-order-gitops-platform-${ENV}-eks"
kubectl create namespace "platform-${ENV}" --dry-run=client -o yaml | kubectl apply -f -
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -

# 1. AWS Load Balancer Controller (ALB + ACM TLS)
helm repo add eks https://aws.github.io/eks-charts && helm repo update
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system \
  --set clusterName="enterprise-order-gitops-platform-${ENV}-eks" \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"="<alb_controller_role_arn>"

# 2. External Secrets Operator (syncs AWS Secrets Manager -> K8s Secret)
helm repo add external-secrets https://charts.external-secrets.io && helm repo update
helm upgrade --install external-secrets external-secrets/external-secrets \
  -n external-secrets --create-namespace
# Annotate platform's ServiceAccount with IRSA role so SecretStore can read runtime_secret_arn:
kubectl create serviceaccount external-secrets-sa -n "platform-${ENV}" --dry-run=client -o yaml | kubectl apply -f -
kubectl annotate serviceaccount external-secrets-sa -n "platform-${ENV}" \
  "eks.amazonaws.com/role-arn=<external_secrets_role_arn>" --overwrite

# 3. Argo CD + GitOps manifests
kubectl apply --server-side --force-conflicts -n argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl rollout status deployment/argocd-server -n argocd --timeout=180s
kubectl apply -f gitops/argocd/appproject-platform.yaml
kubectl apply -f "gitops/argocd/application-${ENV}.yaml"

# 4. Optional monitoring & runtime policy admission
# (Once kube-prometheus-stack / Kyverno CRDs are installed:)
kubectl apply -f deploy/observability/servicemonitor-alerts.yaml
kubectl apply -f deploy/policies/kyverno-clusterpolicies.yaml
```

### Step 5: Configure GitHub Actions Variables & Secrets
Under **GitHub Repo -> Settings -> Secrets and variables -> Actions**:
- **Variables:**
  - `AWS_REGION`: `ap-south-1`
  - `AWS_DEPLOY_ROLE_ARN`: `<github_actions_role_arn from terraform output>`
  - `ECR_REGISTRY`: `<account-id>.dkr.ecr.ap-south-1.amazonaws.com` *(optional — auto-detected on ECR login)*
  - `ECR_REPO_PREFIX`: `enterprise-order-gitops-platform-dev` *(set to `enterprise-order-gitops-platform` if using the shared ECR repo option from Step 0)*
  - `DTRACK_URL`: *(optional)* Dependency-Track URL
- **Secrets:**
  - `DTRACK_API_KEY`: *(optional)* Dependency-Track API key

### Step 6: Verify First Automated CI/CD -> ECR -> GitOps `dev` Sync
Push to `main` (or tag `v1.0.1`). Confirm:
1. **GitHub Actions:** `Verified immutable tag: v1.0.0-sha-<12-char-sha>` and `Verified pushed image: ...@sha256:...` appear in logs, and bot commits `chore(gitops): promote dev to ... [skip ci]` to `main`.
2. **External Secrets synced real DB/Redis credentials:**
   ```bash
   kubectl get externalsecret -n platform-dev
   # STATUS should be: SecretSynced
   ```
3. **Migration Job completed & pods ready:**
   ```bash
   kubectl get jobs,pods,ingress -n platform-dev
   kubectl logs job/db-migrate -n platform-dev
   ```
4. **End-to-end smoke test against your ALB/domain URL:**
   ```bash
   ./scripts/smoke-test.sh https://dev.orders.example.com/api https://dev.orders.example.com
   ```

### Step 7: Progressive Promotion (`dev` -> `staging` -> `prod`) & Rollback
Once `dev` is verified, promote the **exact same immutable tag** (copy it from `deploy/kustomize/overlays/dev/kustomization.yaml`) — never rebuild for staging/prod:
```bash
# Promote dev -> staging (ensure staging overlay uses matching newName ECR URI!)
./scripts/deploy-gitops.sh --env staging --tag v1.0.0-sha-<same-sha> --git-push

# After staging QA passes, promote staging -> prod
./scripts/deploy-gitops.sh --env prod --tag v1.0.0-sha-<same-sha> --git-push

# Emergency declarative rollback (reverts Git tag & pushes so Argo CD selfHeal converges)
./scripts/rollback.sh --env prod --reason "post-release-error-spike" --git-push
```
*(Note: When promoting to `staging`/`prod` the first time, update `newName:` in `deploy/kustomize/overlays/{staging,prod}/kustomization.yaml` to match your ECR URI so Kustomize pulls from ECR instead of `ghcr.io/abhiii71/...`.)*

### Step 8: Tear Down Unused AWS Test Environments (FinOps)
Avoid surprise NAT Gateway / EKS / RDS charges when you finish practicing:
```bash
# Delete Ingress first so AWS Load Balancer Controller removes the ALB cleanly
kubectl delete ingress orders-platform-ingress -n platform-dev --ignore-not-found
cd infra/terraform
terraform destroy -var-file=envs/dev.tfvars
```

---

## 7. Application Services, Data Model & Resilience

### `orders-api` Endpoints (`:8000`, proxied at `:3001/api/*`)

| Endpoint | Method | Purpose | Behavior |
| --- | --- | --- | --- |
| `/healthz` | GET | Liveness probe | `200` while alive; `503` while shutting down. |
| `/readyz` | GET | Readiness probe | Checks `CHAOS_FORCE_FAIL_READY`, shutdown flag, PostgreSQL, and Redis (`503` if any is missing or unhealthy). |
| `/metrics` | GET | Prometheus scrape | Requests, 5xx errors, retries, circuit-breaker trips, latency sum/count. |
| `/v1/orders` | POST | Create order | Atomic TX (`orders` + `outbox_events` + `idempotency_keys`); propagates `X-Request-ID` as `correlation_id`. |
| `/v1/orders/{id}` | GET | Read order status | Reads Redis cache for non-pending orders, falls back to PostgreSQL (`200` / `404`). |
| `/v1/debug/fail` | POST | Chaos hook | Returns `404` unless `ENABLE_DEBUG_ENDPOINTS=true` (enabled locally & in `dev` only). |

### PostgreSQL Tables
- `inventory_items` — SKU stock counts with `CHECK (available_qty >= 0)` (seeded: `SKU-WIDGET-01=100`, `SKU-GADGET-02=5`).
- `orders` — Order state (`PENDING` -> `CONFIRMED` / `REJECTED` / `FAILED`), `correlation_id` index.
- `idempotency_keys` — Prevents duplicate charges/orders on retries.
- `outbox_events` — Async event queue (`NEW`, `RETRY`, `COMPLETED`, `DEAD_LETTER`) with exponential backoff.
- `dead_letter_events` — Stores exhausted poison payloads without halting the worker.
- `schema_migrations` — Tracks applied SQL migration filenames transactionally.

---

## 8. CI/CD, Supply-Chain Security & Policy Guardrails

1. **Syntax gates:** Loops every `scripts/*.sh` + `db/init/*.sh` (`bash -n`) and runs `python3 -m py_compile`.
2. **SAST & Secrets:** Gitleaks secret detection + Semgrep Python/OWASP/Dockerfile scan.
3. **IaC & Policy:** Terraform `fmt`/`validate` + Kustomize render of `local`/`dev`/`staging`/`prod` checked with `conftest test --all-namespaces` (`package k8s.guardrails` enforces non-root, no `:latest`, no missing tag, CPU/memory limits, no `privileged`, no `allowPrivilegeEscalation`, and mandatory FinOps labels).
4. **Build & Supply Chain:** Builds `orders-api`, `inventory-worker`, and `orders-web` with immutable tags (`v1.0.0` baseline in manifests; CI generates real `v1.0.0-sha-<GITHUB_SHA>` tags on build — never `:latest` or `sha-0000000`), generates CycloneDX SBOMs with Syft, enforces Trivy `CRITICAL` gate, and optionally uploads SBOMs to Dependency-Track (`if: env.DTRACK_URL != '' && env.DTRACK_API_KEY != ''`).
5. **Delivery:** On non-PR pushes when `AWS_DEPLOY_ROLE_ARN` is configured, logs in via AWS OIDC, pushes to ECR, and updates/pushes `deploy/kustomize/overlays/dev/kustomization.yaml` with `[skip ci]`.

---

## 9. Observability, Chaos Drills & Incident Runbooks

- **Grafana Dashboard:** Auto-provisioned under **Platform -> Enterprise Order GitOps Platform - RED Metrics** (RPS, 5xx %, average latency ms, retry rate, circuit breaker trips).
- **Chaos Drills:**
  ```bash
  ./scripts/chaos-drill.sh --scenario fail-endpoint       # hits /v1/debug/fail (local/dev only)
  ./scripts/chaos-drill.sh --env local --scenario drift-replica-tamper
  ```
- **Redacted Diagnostics Bundle:** Redacts `key=value`, JSON secrets, DB/Redis URL credentials, and `Bearer` tokens:
  ```bash
  ./scripts/collect-diagnostics.sh --env local
  ```
- **SRE Runbooks:**
  - `docs/runbooks/01-gitops-sync-auto-rollback.md`
  - `docs/runbooks/02-crashloop-oomkilled.md`
  - `docs/runbooks/03-policy-rbac-auth-failure.md`
  - `docs/runbooks/04-db-migrations-outbox-dlq.md`

---

## 10. Automation Scripts Cheat Sheet

| Script | Purpose |
| --- | --- |
| `scripts/validate-all.sh` | Syntax-checks *every* shell script, Python files, Terraform, all 4 Kustomize overlays (+ Conftest if installed), and Docker Compose. |
| `scripts/bootstrap-local.sh` | Starts Compose stack with automatic DB migrations & optional `--with-security` (Dependency-Track). |
| `scripts/bootstrap-cluster.sh` | Creates Kind cluster, installs Argo CD, applies `gitops/argocd/` (or `--local-only` for full in-cluster local stack), and conditionally applies Kyverno/ServiceMonitor CRs. |
| `scripts/migrate.sh` | Runs idempotent SQL migrations with `ON_ERROR_STOP=1`. |
| `scripts/smoke-test.sh` | Tests `/healthz`, `/readyz`, `Idempotency-Key` replay, async worker -> `CONFIRMED`, and `orders-web` `/api/healthz` proxy. |
| `scripts/deploy-gitops.sh` | Rejects `:latest`, fails loudly if no delivery method is present, updates overlay, optionally `--git-push`, auto-rolls back on error. |
| `scripts/rollback.sh` | Declaratively restores `previous_known_good.json`, commits/pushes with `--git-push`, syncs Argo CD/kubectl, logs audit entry. |
| `scripts/drift-check-and-heal.sh` | Runs `kubectl diff -k` and optionally heals drift with `--heal`. |
| `scripts/chaos-drill.sh` | Safe chaos scenarios (`fail-endpoint`, `drift-replica-tamper`, `bad-image-rollback`). |
| `scripts/collect-diagnostics.sh` | Captures cluster/Compose status, events, logs (fully redacted), and GitOps state into `.tar.gz`. |
| `scripts/ensure-tools.sh` | Opt-in Terraform installer helper. |

---

## 11. Troubleshooting & Interview Q&A

- **Why did `orders-api` return `503` on `/readyz`?** By design! Either PostgreSQL or Redis is unreachable or uninitialized. Check `docker compose ps` / `kubectl get pods` and logs with `correlation_id`.
- **Why was my worker stuck previously on a bad outbox event?** In PostgreSQL, any error inside a transaction aborts the entire transaction. Wrapping processing in a nested savepoint (`async with conn.transaction():`) isolates the error so retry/DLQ updates commit cleanly.
- **Why remove `signal.signal` in `orders-api`?** Replacing Uvicorn's signal handlers stops it from initiating graceful shutdown on `SIGTERM`, causing Kubernetes to wait until `SIGKILL` after `terminationGracePeriodSeconds`.
- **Why `--all-namespaces` for Conftest?** Conftest defaults to `package main`; without `--all-namespaces`, policies in `package k8s.guardrails` silently evaluate zero rules and falsely pass!
- **Why `ignoreDifferences` for HPA?** Otherwise Argo CD (`selfHeal: true`) and HPA fight endlessly over `/spec/replicas`.
- **Why `hook: Sync` at wave `1` instead of `hook: PreSync` for `db-migrate`?** Argo CD executes `PreSync` hooks *before* any regular sync wave (`-1`, `0`, ...). On a fresh namespace, `sa-platform-workload`, `ExternalSecret` (`platform-runtime-secrets`), and `db-migrations-sql` wouldn't exist yet, causing a permanent deadlock. Running `db-migrate` as a `Sync` hook at wave `1` guarantees dependencies exist first and apps start afterward in wave `2`.
- **Live `v1` -> `v2` interview demo:** Follow `docs/v2-live-demo.md`.
