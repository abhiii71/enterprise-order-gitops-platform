#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

echo "[validate] Checking shell scripts syntax..."
for s in scripts/*.sh db/init/*.sh; do
  [[ -f "$s" ]] || continue
  bash -n "$s"
  echo "  - $s: OK"
done

echo "[validate] Checking Python syntax..."
python3 -m py_compile app/orders-api/src/main.py app/inventory-worker/src/worker.py
echo "  - orders-api & inventory-worker: OK"

if ! command -v terraform >/dev/null 2>&1; then
  if [[ "${AUTO_INSTALL:-0}" == "1" ]]; then
    "${SCRIPT_DIR}/ensure-tools.sh"
  else
    echo "[validate] terraform not found. Run: AUTO_INSTALL=1 ./scripts/validate-all.sh" >&2
    exit 127
  fi
fi

echo "[validate] Checking Terraform formatting & validation..."
terraform -chdir=infra/terraform fmt -check -recursive
terraform -chdir=infra/terraform init -backend=false >/dev/null
terraform -chdir=infra/terraform validate

echo "[validate] Rendering Kustomize overlays..."
for env in local dev staging prod; do
  rendered="/tmp/rendered-${env}.yaml"
  kubectl kustomize "deploy/kustomize/overlays/${env}" > "${rendered}"
  echo "  - ${env}: OK"
  if command -v conftest >/dev/null 2>&1; then
    conftest test "${rendered}" --policy deploy/policies/k8s_guardrails.rego --all-namespaces
  fi
done
if ! command -v conftest >/dev/null 2>&1; then
  if [[ "${STRICT_POLICY:-0}" == "1" ]]; then
    echo "[validate] conftest not found and STRICT_POLICY=1" >&2
    exit 127
  fi
  echo "[validate] Note: conftest not installed; OPA policy check runs in CI (or install conftest locally)."
fi

echo "[validate] Validating Docker Compose config..."
[[ -f .env ]] || cp .env.example .env
docker compose config --quiet
echo "[validate] All checks passed."
