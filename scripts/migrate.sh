#!/usr/bin/env bash
set -euo pipefail

DB_URL="${DATABASE_URL:-postgresql://orders_app:orders_pass_local@localhost:5432/orders_db}"
DRY_RUN=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MIG_DIR="${SCRIPT_DIR}/../db/migrations"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --db-url) DB_URL="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ $DRY_RUN -eq 1 ]]; then
  ls -1 "${MIG_DIR}"/*.sql
  exit 0
fi

psql "${DB_URL}" -v ON_ERROR_STOP=1 -c "CREATE TABLE IF NOT EXISTS schema_migrations (version VARCHAR(128) PRIMARY KEY, applied_at TIMESTAMPTZ DEFAULT NOW());"

for f in "${MIG_DIR}"/*.sql; do
  ver="$(basename "$f")"
  applied="$(psql "${DB_URL}" -tAc "SELECT 1 FROM schema_migrations WHERE version='${ver}'")"
  if [[ "${applied}" == "1" ]]; then
    echo "[migrate] Skipping already applied: ${ver}"
    continue
  fi
  echo "[migrate] Applying ${ver}..."
  psql "${DB_URL}" -v ON_ERROR_STOP=1 -1 -f "${f}"
  psql "${DB_URL}" -v ON_ERROR_STOP=1 -c "INSERT INTO schema_migrations (version) VALUES ('${ver}');"
done
echo "[migrate] All migrations complete."
