#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${1:-http://127.0.0.1:8000}"
WEB_URL="${2:-http://127.0.0.1:3001}"

echo "[smoke] Checking API liveness and readiness at ${BASE_URL}..."
curl -fsS "${BASE_URL}/healthz" | grep -q '"status":"alive"'
curl -fsS "${BASE_URL}/readyz" | grep -q '"status":"ready"'

IDEMP_KEY="smoke-$(date +%s)-$RANDOM"
RESP1="$(curl -fsS -X POST "${BASE_URL}/v1/orders" -H "Content-Type: application/json" -H "Idempotency-Key: ${IDEMP_KEY}" -d '{"sku":"SKU-WIDGET-01","quantity":1,"customer_name":"Smoke Test"}')"
RESP2="$(curl -fsS -X POST "${BASE_URL}/v1/orders" -H "Content-Type: application/json" -H "Idempotency-Key: ${IDEMP_KEY}" -d '{"sku":"SKU-WIDGET-01","quantity":1,"customer_name":"Smoke Test"}')"

python3 -c 'import json, sys; assert json.loads(sys.argv[1]) == json.loads(sys.argv[2])' "${RESP1}" "${RESP2}" \
  || { echo "[smoke] Idempotency replay mismatch!" >&2; exit 1; }

ORDER_ID="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["order_id"])' "${RESP1}")"
echo "[smoke] Waiting for inventory-worker to process order ${ORDER_ID}..."
STATUS="PENDING"
for i in $(seq 1 15); do
  ORD="$(curl -fsS "${BASE_URL}/v1/orders/${ORDER_ID}")"
  STATUS="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["status"])' "${ORD}")"
  if [[ "${STATUS}" != "PENDING" ]]; then
    break
  fi
  sleep 1
done
if [[ "${STATUS}" != "CONFIRMED" ]]; then
  echo "[smoke] Expected order ${ORDER_ID} status CONFIRMED, got '${STATUS}'" >&2
  exit 1
fi

echo "[smoke] Checking orders-web reverse proxy at ${WEB_URL}/api/healthz..."
if curl -fsS "${WEB_URL}/api/healthz" | grep -q '"status":"alive"'; then
  echo "[smoke] Web proxy OK."
else
  echo "[smoke] Warning: ${WEB_URL}/api/healthz unreachable (skipping web check if running API-only)."
fi

echo "[smoke] All checks passed. Order ${ORDER_ID} -> ${STATUS}"
