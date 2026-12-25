#!/usr/bin/env bash
set -euo pipefail

ENV_NAME="dev"
HEAL=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift 2 ;;
    --heal) HEAL=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY_DIR="${SCRIPT_DIR}/../deploy/kustomize/overlays/${ENV_NAME}"

if kubectl diff -k "${OVERLAY_DIR}" >/tmp/drift-${ENV_NAME}.diff 2>&1; then
  echo "[drift] No drift detected for ${ENV_NAME}."
  exit 0
fi
cat "/tmp/drift-${ENV_NAME}.diff"
if [[ $HEAL -eq 1 ]]; then
  kubectl apply -k "${OVERLAY_DIR}"
  echo "[drift] Drift healed."
else
  exit 1
fi
