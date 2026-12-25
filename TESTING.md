# Testing Guide (`TESTING.md`)

Exact copy-paste steps to test this platform yourself **locally (Docker Compose & Kind)** and **on AWS (read-only first, then after deployment)**, with expected outputs and cleanup commands.

---

## 1. Prerequisites & Tool Check

```bash
for t in docker kubectl kustomize helm terraform kind aws python3 psql jq curl; do
  command -v "$t" >/dev/null && echo "$t: OK" || echo "$t: MISSING"
done
docker compose version
```

Expected: `docker`, `kubectl`, `kustomize`, `helm`, `terraform`, `kind`, `aws`, `python3`, `psql`, `jq`, `curl` all print `OK`, and `docker compose version` prints v2+.  
Optional tools (also runnable via Docker in CI): `conftest`, `trivy`, `syft`, `gitleaks`, `semgrep`, `argocd`, `kyverno`, `pytest`.

---

## 2. Static Validation (No Running Containers Needed)

```bash
./scripts/validate-all.sh
```

Expected output:
- All 13 shell scripts (`scripts/*.sh`, `db/init/*.sh`): `OK`
- Python syntax (`orders-api` & `inventory-worker`): `OK`
- Terraform: `Success! The configuration is valid.`
- Kustomize overlays (`local`, `dev`, `staging`, `prod`): `OK`
- Docker Compose config: exits `0`

### OPA / Conftest Policy Check (via Docker)
```bash
for env in local dev staging prod; do
  kubectl kustomize "deploy/kustomize/overlays/${env}" > "/tmp/rendered-${env}.yaml"
  docker run --rm -v "/tmp:/tmp" -v "$PWD:/work" openpolicyagent/conftest:v0.56.0 test \
    "/tmp/rendered-${env}.yaml" --policy /work/deploy/policies/k8s_guardrails.rego --all-namespaces
done
rm -f /tmp/rendered-*.yaml
```

Expected output:
- `local`: `176 tests, 176 passed, 0 failures`
- `dev`, `staging`, `prod`: `152 tests, 152 passed, 0 failures` each

---

## 3. Local Stack Test (Docker Compose)

### Start the Stack
```bash
cp -n .env.example .env   # only if .env is missing or stale
./scripts/bootstrap-local.sh
```

Expected:
- `postgres`, `redis`, `orders-api`, `orders-web` show `healthy`; `migrate` exited `0`; `inventory-worker`, `prometheus`, `grafana` are `running`.
- Prints URLs for UI (`:3001`), API (`:8000`), Prometheus (`:9090`), Grafana (`:3000`).

### Run Smoke Test (End-to-End `CONFIRMED` Order + Web Proxy)
```bash
./scripts/smoke-test.sh
```

Expected:
- `[smoke] Web proxy OK.`
- `[smoke] All checks passed. Order <uuid> -> CONFIRMED`

### Test Error & Resilience Paths

**a) Idempotency-Key mismatch -> `409 Conflict`:**
```bash
K="test-$(date +%s)"
curl -s -o /dev/null -w "first=%{http_code}\n" -X POST http://127.0.0.1:8000/v1/orders \
  -H "Content-Type: application/json" -H "Idempotency-Key: $K" \
  -d '{"sku":"SKU-WIDGET-01","quantity":1,"customer_name":"A"}'
curl -s -o /dev/null -w "mismatch=%{http_code}\n" -X POST http://127.0.0.1:8000/v1/orders \
  -H "Content-Type: application/json" -H "Idempotency-Key: $K" \
  -d '{"sku":"SKU-WIDGET-01","quantity":2,"customer_name":"A"}'
```
Expected: `first=201`, `mismatch=409`.

**b) Unknown SKU -> `404 Not Found`:**
```bash
curl -s -o /dev/null -w "unknown_sku=%{http_code}\n" -X POST http://127.0.0.1:8000/v1/orders \
  -H "Content-Type: application/json" -d '{"sku":"NO-SUCH-SKU","quantity":1,"customer_name":"A"}'
```
Expected: `unknown_sku=404`.

**c) Out-of-stock -> `REJECTED / OUT_OF_STOCK`:**
```bash
OID=$(curl -fsS -X POST http://127.0.0.1:3001/api/v1/orders \
  -H "Content-Type: application/json" \
  -d '{"sku":"SKU-GADGET-02","quantity":99,"customer_name":"OOS"}' | jq -r '.order_id')
sleep 2
curl -fsS "http://127.0.0.1:3001/api/v1/orders/${OID}" | jq .
```
Expected: `"status": "REJECTED"`, `"failure_reason": "OUT_OF_STOCK"`.

**d) Poison outbox event -> `DEAD_LETTER` without stalling worker:**
```bash
docker compose exec -T postgres psql -U orders_app -d orders_db -c \
  "INSERT INTO outbox_events (id, event_type, payload, status, attempts) VALUES ('demo-poison', 'ORDER_CREATED', '{\"bad\":1}'::jsonb, 'NEW', 2);"
sleep 2
docker compose exec -T postgres psql -U orders_app -d orders_db -c \
  "SELECT id, status, attempts, last_error FROM outbox_events WHERE id='demo-poison';"
docker compose exec -T postgres psql -U orders_app -d orders_db -c \
  "SELECT event_id, error_message FROM dead_letter_events WHERE event_id='demo-poison';"
# Clean up test row:
docker compose exec -T postgres psql -U orders_app -d orders_db -c \
  "DELETE FROM dead_letter_events WHERE event_id='demo-poison'; DELETE FROM outbox_events WHERE id='demo-poison';"
```
Expected: `status = DEAD_LETTER`, `attempts = 3`, `last_error = KeyError: 'order_id'`, 1 row in `dead_letter_events`.

**e) Strict `/readyz` fails on Redis outage (`503`) while `/healthz` stays `200`:**
```bash
docker compose stop redis
curl -s -o /dev/null -w "readyz=%{http_code}\n" http://127.0.0.1:8000/readyz
curl -s -o /dev/null -w "healthz=%{http_code}\n" http://127.0.0.1:8000/healthz
docker compose start redis
sleep 3
curl -s -o /dev/null -w "recovered=%{http_code}\n" http://127.0.0.1:8000/readyz
```
Expected: `readyz=503`, `healthz=200`, `recovered=200`.

**f) Graceful `SIGTERM` shutdown:**
```bash
docker compose stop orders-api inventory-worker
docker inspect -f '{{.Name}} exit={{.State.ExitCode}}' \
  enterprise-order-gitops-platform-orders-api-1 \
  enterprise-order-gitops-platform-inventory-worker-1
docker compose start orders-api inventory-worker
```
Expected: both print `exit=0`.

**g) Observability (Prometheus & Grafana):**
```bash
# Set from your .env (defaults shown in .env.example)
GRAFANA_USER="${GRAFANA_ADMIN_USER:-admin}"
GRAFANA_PASS="${GRAFANA_ADMIN_PASSWORD:?Set GRAFANA_ADMIN_PASSWORD from .env}"
curl -fsS http://127.0.0.1:9090/api/v1/targets | jq -r '.data.activeTargets[] | "\(.labels.job): \(.health)"'
curl -fsS -u "${GRAFANA_USER}:${GRAFANA_PASS}" http://127.0.0.1:3000/api/datasources | jq -r '.[].name'
curl -fsS -u "${GRAFANA_USER}:${GRAFANA_PASS}" http://127.0.0.1:3000/api/search | jq -r '.[].title'
```
Expected: `orders-api: up`, `Prometheus`, and `Enterprise Order GitOps Platform - RED Metrics`.

**h) Deploy script refuses false success:**
```bash
./scripts/deploy-gitops.sh --env dev --tag v9-fake
echo "exit=$?"
```
Expected: error message mentioning no delivery mechanism, `exit=1`.

**i) Browser UI:** Open `http://127.0.0.1:3001`, submit an order for `SKU-WIDGET-01`, quantity `1`. Expected: badge shows `v1.0.0`, status flips from `PENDING` to `CONFIRMED`.

---

## 4. Local Kubernetes Test (Kind `platform-local`)

```bash
kubectl config current-context   # Confirm: kind-enterprise-order-platform
./scripts/bootstrap-cluster.sh --local-only --skip-argocd
kubectl get pods,jobs,svc -n platform-local
```
Expected: `job/db-migrate` is `Complete 1/1`; `postgres-0`, `redis`, `orders-api`, `inventory-worker`, `orders-web` are `1/1 Running` with `0` restarts.

Test end-to-end order through the web proxy inside Kind:
```bash
kubectl port-forward -n platform-local svc/orders-web 13001:8080 &
PF_PID=$!
sleep 2
curl -fsS http://127.0.0.1:13001/api/readyz
OID=$(curl -fsS -X POST http://127.0.0.1:13001/api/v1/orders \
  -H "Content-Type: application/json" \
  -d '{"sku":"SKU-WIDGET-01","quantity":1,"customer_name":"Kind Test"}' | jq -r '.order_id')
sleep 2
curl -fsS "http://127.0.0.1:13001/api/v1/orders/${OID}" | jq .
kill $PF_PID
```
Expected: `"status": "ready"`, then `"status": "CONFIRMED"`.

Check drift:
```bash
./scripts/drift-check-and-heal.sh --env local
```
Expected: `[drift] No drift detected for local.`

---

## 5. AWS Checks & Deployment Tests

### Read-Only Pre-Deploy Checks (Free, Zero Changes)
```bash
aws sts get-caller-identity          # Verify account before anything!
terraform -chdir=infra/terraform fmt -check -recursive
terraform -chdir=infra/terraform init -backend=false
terraform -chdir=infra/terraform validate
terraform -chdir=infra/terraform plan -var-file=envs/dev.tfvars -var="budget_alert_email=you@domain.com"
```
Expected: `fmt` clean, `Success! The configuration is valid.`, and a plan showing VPC, subnets, NAT GW, EKS, node group, RDS, ElastiCache, ECR repos, S3 SBOM bucket, IAM roles, Secrets Manager, CloudWatch log group, SNS topic, and Budget.

### Post-Deploy AWS Verification (After Approval & Deploy)
See [README.md Section 6](README.md#6-smooth-deployment-runbook-local---aws-all-future-changes-checklist) for the full deployment steps, then run:
```bash
kubectl get externalsecret -n platform-dev    # Expected: SecretSynced
kubectl get jobs,pods,ingress -n platform-dev # Expected: db-migrate Complete, pods 1/1 Running
./scripts/smoke-test.sh https://dev.orders.example.com/api https://dev.orders.example.com
```

---

## 6. Cleanup

```bash
# Local Compose (add -v only if you want to wipe Postgres data)
docker compose down

# Local Kind namespace only (keeps cluster)
kubectl delete namespace platform-local --ignore-not-found

# Entire Kind cluster
kind delete cluster --name enterprise-order-platform

# AWS (after future deploy — delete Ingress first so ALB Controller deletes the ALB!)
kubectl delete ingress orders-platform-ingress -n platform-dev --ignore-not-found
terraform -chdir=infra/terraform destroy -var-file=envs/dev.tfvars
```
