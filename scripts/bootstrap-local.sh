#!/usr/bin/env bash
set -euo pipefail

DRY_RUN=0
WITH_SECURITY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --with-security) WITH_SECURITY=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

[[ -f .env ]] || cp .env.example .env

if [[ $DRY_RUN -eq 1 ]]; then
  echo "[dry-run] Would start compose stack (postgres, redis, migrate, orders-api, inventory-worker, orders-web, prometheus, grafana; with_security=${WITH_SECURITY}) and wait for /readyz"
  exit 0
fi

if [[ $WITH_SECURITY -eq 1 ]]; then
  docker compose --profile security up -d --build
else
  docker compose up -d --build postgres redis migrate orders-api inventory-worker orders-web prometheus grafana
fi

echo "[bootstrap] Waiting for orders-api /readyz..."
for i in $(seq 1 40); do
  if curl -fsS http://127.0.0.1:8000/readyz >/dev/null 2>&1; then
    echo "[bootstrap] Local stack ready:"
    echo "  - Frontend UI (v1): http://127.0.0.1:3001"
    echo "  - API health/ready: http://127.0.0.1:8000/healthz  |  http://127.0.0.1:8000/readyz"
    echo "  - API metrics:      http://127.0.0.1:8000/metrics"
    echo "  - Prometheus:       http://127.0.0.1:9090"
    echo "  - Grafana:          http://127.0.0.1:3000 (admin / admin_local_change_me)"
    [[ $WITH_SECURITY -eq 1 ]] && echo "  - Dependency-Track: http://127.0.0.1:8082"
    exit 0
  fi
  sleep 2
done
echo "[bootstrap] Timed out waiting for /readyz" >&2
docker compose logs --tail=30 orders-api migrate || true
exit 1
