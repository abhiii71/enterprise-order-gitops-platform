#!/usr/bin/env bash
set -euo pipefail

ENV_NAME="dev"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
NS="platform-${ENV_NAME}"
OUT_DIR="$(mktemp -d "/tmp/diag-XXXXXX")"
ARCHIVE="${REPO_ROOT}/diagnostics-${ENV_NAME}-$(date -u +%Y%m%dT%H%M%SZ).tar.gz"
trap 'rm -rf "${OUT_DIR}"' EXIT

redact_file() {
  local target="$1"
  [[ -f "${target}" ]] || return 0
  python3 - "$target" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path, "r", errors="replace").read()

patterns = [
    # key=value secrets & URLs
    (re.compile(r'(?i)\b(password|passwd|secret|token|api[_-]?key|access[_-]?key|authorization|DATABASE_URL|REDIS_URL)=([^\s"\',;]+)'), r'\1=***REDACTED***'),
    # JSON fields: "password": "secret", "api_key": "..."
    (re.compile(r'(?i)("(?:password|passwd|secret|token|api[_-]?key|access[_-]?key|authorization|database_url|redis_url)"\s*:\s*)"[^"]*"'), r'\1"***REDACTED***"'),
    # Connection strings with credentials: postgresql://user:pass@host, redis://:pass@host, jdbc:...
    (re.compile(r'(?i)\b((?:postgres(?:ql)?|redis|rediss|mysql|mongodb|jdbc:[a-z0-9]+)://)([^\s:@/]*):([^\s@/]+)@'), r'\1\2:***REDACTED***@'),
    # Bearer tokens
    (re.compile(r'(?i)\b(Bearer\s+)[A-Za-z0-9\-._~+/]+=*'), r'\1***REDACTED***'),
]
for pat, repl in patterns:
    text = pat.sub(repl, text)

open(path, "w").write(text)
PY
}

if command -v kubectl >/dev/null 2>&1; then
  kubectl get pods,svc,ingress,hpa,pdb -n "${NS}" > "${OUT_DIR}/resources.txt" 2>&1 || true
  kubectl get events -n "${NS}" --sort-by='.lastTimestamp' > "${OUT_DIR}/events.txt" 2>&1 || true
  kubectl logs -l app.kubernetes.io/name=orders-api -n "${NS}" --tail=200 > "${OUT_DIR}/orders-api.log" 2>&1 || true
  kubectl logs -l app.kubernetes.io/name=inventory-worker -n "${NS}" --tail=200 > "${OUT_DIR}/inventory-worker.log" 2>&1 || true
fi

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  docker compose -f "${REPO_ROOT}/docker-compose.yml" ps > "${OUT_DIR}/compose-ps.txt" 2>&1 || true
  docker compose -f "${REPO_ROOT}/docker-compose.yml" logs --tail=200 orders-api inventory-worker > "${OUT_DIR}/compose-app.log" 2>&1 || true
fi

for f in "${OUT_DIR}"/*.log "${OUT_DIR}"/*.txt; do
  redact_file "$f"
done

[[ -d "${REPO_ROOT}/.gitops-state" ]] && cp -r "${REPO_ROOT}/.gitops-state" "${OUT_DIR}/gitops-state"
tar -czf "${ARCHIVE}" -C "${OUT_DIR}" .
echo "[diagnostics] Saved redacted bundle: ${ARCHIVE}"
