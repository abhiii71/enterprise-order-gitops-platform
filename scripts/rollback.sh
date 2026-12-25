#!/usr/bin/env bash
set -euo pipefail

ENV_NAME="dev"
REASON="manual-rollback"
GIT_COMMIT=0
GIT_PUSH=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift 2 ;;
    --reason) REASON="$2"; shift 2 ;;
    --git-commit) GIT_COMMIT=1; shift ;;
    --git-push) GIT_COMMIT=1; GIT_PUSH=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

case "${ENV_NAME}" in
  local|dev|staging|prod) ;;
  *) echo "[rollback] Error: --env must be one of local, dev, staging, prod." >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/deploy/kustomize/overlays/${ENV_NAME}"
STATE_DIR="${REPO_ROOT}/.gitops-state/${ENV_NAME}"
PREV_FILE="${STATE_DIR}/previous_known_good.json"
HISTORY_LOG="${STATE_DIR}/rollback-history.log"
NS="platform-${ENV_NAME}"
mkdir -p "${STATE_DIR}"

if [[ ! -f "${PREV_FILE}" ]]; then
  echo "[rollback] No previous_known_good.json for ${ENV_NAME}; attempting kubectl rollout undo..." >&2
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "[dry-run] Would run kubectl rollout undo in ${NS}"
    exit 0
  fi
  kubectl rollout undo deployment/orders-api -n "${NS}"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) | env=${ENV_NAME} | reason=${REASON} | method=rollout-undo" >> "${HISTORY_LOG}"
  exit 0
fi

PREV_TAG="$(python3 -c "import json, sys; print(json.load(open(sys.argv[1]))['tag'])" "${PREV_FILE}")"

if [[ $DRY_RUN -eq 1 ]]; then
  echo "[dry-run] Would restore ${OVERLAY_DIR}/kustomization.yaml -> ${PREV_TAG} (git_commit=${GIT_COMMIT}, git_push=${GIT_PUSH})"
  exit 0
fi

sed -i -E "s/(newTag: ).*/\1${PREV_TAG}/" "${OVERLAY_DIR}/kustomization.yaml"

if [[ $GIT_COMMIT -eq 1 ]]; then
  git -C "${REPO_ROOT}" add "${OVERLAY_DIR}/kustomization.yaml"
  if ! git -C "${REPO_ROOT}" diff --cached --quiet; then
    git -C "${REPO_ROOT}" commit -m "revert(gitops): rollback ${ENV_NAME} to ${PREV_TAG} (${REASON})"
  fi
fi

if [[ $GIT_PUSH -eq 1 ]]; then
  git -C "${REPO_ROOT}" push origin HEAD
fi

if command -v argocd >/dev/null 2>&1; then
  argocd app sync "platform-${ENV_NAME}" --timeout 120 || true
  argocd app wait "platform-${ENV_NAME}" --health --sync --timeout 120 || true
elif kubectl cluster-info >/dev/null 2>&1; then
  kubectl apply -k "${OVERLAY_DIR}" || true
  kubectl rollout status deployment/orders-api -n "${NS}" --timeout=90s || true
fi

cp "${PREV_FILE}" "${STATE_DIR}/current.json"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) | env=${ENV_NAME} | restored_tag=${PREV_TAG} | reason=${REASON} | git_push=${GIT_PUSH}" >> "${HISTORY_LOG}"
echo "[rollback] Restored ${ENV_NAME} -> ${PREV_TAG}."
