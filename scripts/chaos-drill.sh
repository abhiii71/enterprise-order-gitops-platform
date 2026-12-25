#!/usr/bin/env bash
set -euo pipefail

ENV_NAME="dev"
SCENARIO="drift-replica-tamper"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift 2 ;;
    --scenario) SCENARIO="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NS="platform-${ENV_NAME}"

case "${SCENARIO}" in
  drift-replica-tamper)
    kubectl scale deployment/orders-api -n "${NS}" --replicas=4
    "${SCRIPT_DIR}/drift-check-and-heal.sh" --env "${ENV_NAME}" --heal
    ;;
  bad-image-rollback)
    "${SCRIPT_DIR}/deploy-gitops.sh" --env "${ENV_NAME}" --tag "v0.0.0-broken-image" --apply-direct || true
    ;;
  fail-endpoint)
    curl -i -s -X POST "http://127.0.0.1:8000/v1/debug/fail?mode=error" | head -n 12
    ;;
  *)
    echo "Supported scenarios: drift-replica-tamper, bad-image-rollback, fail-endpoint" >&2
    exit 2
    ;;
esac
