# Platform Status Report (`STATUS.md`)

**Branch:** `fix/audit-and-verify` (based on `main` at `41cecd2`)  
**Date:** 2026-12-25  
**AWS Credentials Configured Locally:** No (`Unable to locate credentials`)  
**Local Kubernetes Context:** `kind-enterprise-order-platform`

---

## 1. Component Status Table

| Component | Status | Evidence | Key Files |
| --- | --- | --- | --- |
| `orders-api` (FastAPI) | **Fixed & Working (verified)** | Rebuilt & healthy in Compose and Kind; `CONFIRMED`, `REJECTED`, `404`, `409`, `503` on Redis outage, `200` on recovery, `SIGTERM` exit `0`, matching `correlation_id`. Fixed env vars `RETRY_MAX_ATTEMPTS` / `RETRY_BASE_DELAY_SECONDS`. | `app/orders-api/src/main.py`, `app/orders-api/Dockerfile` |
| `inventory-worker` | **Working (verified)** | Rebuilt & healthy in Compose and Kind; `CONFIRMED` & `OUT_OF_STOCK` verified; poison event -> `DEAD_LETTER` via nested savepoint without stalling valid orders; `SIGTERM` exit `0`; matching `correlation_id`. | `app/inventory-worker/src/worker.py`, `app/inventory-worker/Dockerfile` |
| `orders-web` (nginx UI/proxy) | **Working (verified)** | Non-root `nginxinc/nginx-unprivileged:alpine-slim` (`0` Trivy CRITICAL CVEs); `/api/*` proxy tested end-to-end in both Compose (`:3001`) and Kind (`port-forward`). | `app/orders-web/index.html`, `nginx.conf`, `Dockerfile` |
| PostgreSQL 16 + Migrations (Compose) | **Working (verified)** | One-shot `migrate` service completes before API/worker start; `001` and `002` applied idempotently. | `docker-compose.yml`, `db/migrations/*.sql`, `db/init/01-create-dtrack-db.sh` |
| Redis 7 (Compose & Kind) | **Working (verified)** | Healthy in Compose and Kind; outage triggers `/readyz` `503` and recovers cleanly to `200`. | `docker-compose.yml`, `deploy/kustomize/components/local-data-layer/redis.yaml` |
| Prometheus & Grafana (Compose) | **Working (verified)** | Prometheus target `orders-api` = `up`; Grafana auto-provisions `Prometheus` datasource & `RED Metrics` dashboard. | `deploy/observability/` |
| Dependency-Track (`security` profile) | **Not tested** | `dtrack-init` DB script & Compose config validated, but `--profile security` stack was not started in this run. | `docker-compose.yml`, `db/init/01-create-dtrack-db.sh` |
| Kustomize `local` overlay (Kind) | **Working (verified)** | Deployed to `platform-local`: `db-migrate` Job `Complete 1/1`, all 5 pods `1/1 Running (0 restarts)`, E2E order `CONFIRMED`, `drift-check-and-heal.sh` reported zero drift. | `deploy/kustomize/overlays/local/`, `components/local-data-layer/` |
| Kustomize `dev` / `staging` / `prod` overlays | **Fixed & Working (static)** | Rendered cleanly & passed Conftest `152/152` each. Removed unused `tls.secretName` from ALB `Ingress`. Runtime deploy **not tested** on AWS. | `deploy/kustomize/base/`, `overlays/{dev,staging,prod}/` |
| OPA / Conftest policies | **Working (verified)** | `openpolicyagent/conftest:v0.56.0 --all-namespaces` passed `local` (176/176) and `dev`/`staging`/`prod` (152/152 each) locally and in GitHub Actions. | `deploy/policies/k8s_guardrails.rego`, `infra/terraform/policies/terraform_guardrails.rego` |
| Kyverno & ServiceMonitor/Alerts | **Not tested** | YAML valid, skipped by `bootstrap-cluster.sh` because CRDs aren't installed in vanilla Kind. | `deploy/policies/kyverno-clusterpolicies.yaml`, `deploy/observability/servicemonitor-alerts.yaml` |
| GitHub Actions CI/CD | **Working (CI gates)** / **Not tested (ECR push)** | Run `51775935886` on `41cecd2` **passed** all gates (Gitleaks, Semgrep, Terraform, Kustomize, Conftest, Syft, Trivy). OIDC/ECR push/GitOps commit skipped until `AWS_DEPLOY_ROLE_ARN` is configured. | `.github/workflows/ci-cd-devsecops-gitops.yml` |
| AWS Terraform IaC (`infra/terraform/`) | **Fixed (static valid)** / **Not tested (plan/apply)** | `fmt -check` and `validate` pass. Fixed critical EKS -> RDS/Redis SG output bug (`cluster_security_group_id`) and tightened GitHub OIDC trust policy to `main` & `v*` tags. `terraform plan` blocked by missing AWS credentials. | `infra/terraform/` |
| Argo CD manifests | **Not tested** | Valid YAML with real repo URL and `ignoreDifferences` for HPA; not synced against live remote repo in this run. Old `platform-dev` pods exist in Kind from before fixes. | `gitops/argocd/*.yaml` |
| Automation scripts (`scripts/`) | **Working (verified)** | All 13 shell scripts pass `bash -n`; `validate-all.sh`, `bootstrap-local.sh`, `bootstrap-cluster.sh --local-only`, `smoke-test.sh`, `drift-check-and-heal.sh` ran live; `deploy-gitops.sh` verified to exit non-zero without delivery method; redaction logic verified. | `scripts/*.sh` |
| Docs (`README.md`, `app/README.md`, runbooks) | **Fixed** | Updated stale base image tags (`python:3.12-slim`, `nginxinc/nginx-unprivileged:alpine-slim`) and added K8s migration ConfigMap reminder in `docs/v2-live-demo.md`. | `README.md`, `app/README.md`, `docs/` |
| Automated unit/integration test suite | **Missing** | No `tests/` directory or `pytest` suite yet (only `smoke-test.sh` & `py_compile`). | *(none)* |
| Secret hygiene | **Working (verified)** | Zero cloud keys (`AKIA...`), GitHub tokens, or private keys in working tree or git history. Only local dev default passwords (`orders_pass_local`, `admin_local_change_me`) exist. | `.gitleaks.toml`, `.env.example` |

---

## 2. AWS Resources Terraform Would Create (Per Environment) & Rough Monthly Cost

> Estimates are approximate for `ap-south-1` (Mumbai) assuming 24x7 runtime — actual bills depend on AWS pricing, Spot availability, data transfer, and logs.

| Environment | Major Resources | Rough Monthly Cost (USD) |
| --- | --- | --- |
| **`dev`** | VPC, 1 NAT GW, EKS control plane, 1x `t3.medium` Spot node, 1x `db.t4g.micro` RDS PG16 (20 GB gp3), 1x `cache.t4g.micro` ElastiCache Redis 7, 3 ECR repos, 1 S3 bucket, KMS key, Secrets Manager, CloudWatch Logs (14d), SNS, Budget | **~$125–$160 / mo** (`EKS ~$73`, `NAT ~$33`, `RDS ~$13`, `Redis ~$12`, `EC2 Spot ~$10–15`, `misc ~$5`) |
| **`staging`** | Same + 2x `t3.medium` Spot, `db.t4g.small`, `cache.t4g.small` | **~$165–$215 / mo** |
| **`prod`** | VPC, 2 NAT GWs, EKS control plane, 3x `t3.large` On-Demand, Multi-AZ `db.t4g.medium` RDS, 2-node `cache.t4g.small` Redis, 30d logs | **~$420–$560 / mo** |

*(Tip: delete Ingress & run `terraform destroy -var-file=envs/dev.tfvars` after testing to stop NAT/EKS/RDS billing.)*

---

## 3. Remaining Items (Priority Order)

1. **P1 — AWS Credentials & `terraform plan`:** Configure AWS creds locally (`aws configure` / `aws sso login`) and review the real `terraform plan` before any `apply`.
2. **P1 — Secrets out of Terraform state:** `infra/terraform/modules/database/main.tf` currently stores `DATABASE_URL` and `REDIS_URL` (containing passwords) in `aws_secretsmanager_secret_version.runtime`, which persists them in `*.tfstate`. Switch to generating/populating the runtime secret outside Terraform state (or ephemeral resources in Terraform >= 1.11) + enable S3 backend encryption.
3. **P1 — Shared ECR repository decision:** Switch `registry_storage/main.tf` from `${var.name_prefix}/${each.key}` to `${var.project_name}/${each.key}` so `dev`, `staging`, and `prod` promote the exact same immutable image digest.
4. **P2 — Restrict EKS public API CIDR:** Set `public_access_cidrs` on `aws_eks_cluster.this` (or disable public endpoint once VPN/bastion exists).
5. **P2 — Remove duplicated SQL migrations:** Replace inline SQL in `deploy/kustomize/base/db-migrations-configmap.yaml` with a single-source generation step from `db/migrations/*.sql` (or an init container image).
6. **P2 — Add `pytest` unit & integration tests (`tests/`):** Cover `CircuitBreaker`, `retry_with_backoff`, idempotency, worker savepoint/DLQ, and API routes.
7. **P3 — Wire unused AWS resources:** Either upload Syft SBOMs to `aws_s3_bucket.sbom_artifacts` and wire CloudWatch/SNS alarms, or remove them if unused.
8. **P3 — Minor polish:**
   - Refresh local `.env` from `.env.example` (removes stale keys `DB_STATEMENT_TIMEOUT_MS`, `OUTBOUND_TIMEOUT_SECONDS`, `RETRY_MAX_DELAY_SECONDS`).
   - Harmonize `POST /v1/orders` (`order_id`) vs `GET /v1/orders/{id}` (`id`) JSON field name (coordinated with `orders-web` and `smoke-test.sh`).
   - Add `# HELP` / `# TYPE` lines to `/metrics`.
   - Test Dependency-Track `--profile security` stack when ready (`./scripts/bootstrap-local.sh --with-security`).
   - Note: existing Kind `platform-dev` namespace holds old pre-fix pods (left untouched; clean up when ready with `kubectl delete ns platform-dev`).
