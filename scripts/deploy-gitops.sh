#!/usr/bin/env bash
set -euo pipefail

ENV_NAME="dev"
NEW_TAG=""
APPLY_DIRECT=0
GIT_COMMIT=0
GIT_PUSH=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift 2 ;;
    --tag) NEW_TAG="$2"; shift 2 ;;
    --apply-direct) APPLY_DIRECT=1; shift ;;
    --git-commit) GIT_COMMIT=1; shift ;;
    --git-push) GIT_COMMIT=1; GIT_PUSH=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

case "${ENV_NAME}" in
  local|dev|staging|prod) ;;
  *) echo "[deploy-gitops] Error: --env must be one of local, dev, staging, prod." >&2; exit 2 ;;
esac

if [[ -z "${NEW_TAG}" || "${NEW_TAG}" == "latest" ]]; then
  echo "[deploy-gitops] Error: --tag must be an immutable non-empty tag (never 'latest')." >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/deploy/kustomize/overlays/${ENV_NAME}"
STATE_DIR="${REPO_ROOT}/.gitops-state/${ENV_NAME}"
NS="platform-${ENV_NAME}"
mkdir -p "${STATE_DIR}"

CURRENT_FILE="${STATE_DIR}/current.json"
PREV_FILE="${STATE_DIR}/previous_known_good.json"

on_err() {
  local rc=$?
  echo "[deploy-gitops] Failure detected (exit=${rc}). Triggering auto-rollback..." >&2
  local rb_args=(--env "${ENV_NAME}" --reason "deploy-failed-${NEW_TAG}")
  [[ $GIT_COMMIT -eq 1 ]] && rb_args+=(--git-commit)
  [[ $GIT_PUSH -eq 1 ]] && rb_args+=(--git-push)
  "${SCRIPT_DIR}/rollback.sh" "${rb_args[@]}" || true
  exit "${rc}"
}
trap on_err ERR

if [[ $DRY_RUN -eq 1 ]]; then
  echo "[dry-run] Would update ${OVERLAY_DIR}/kustomization.yaml to ${NEW_TAG} (git_commit=${GIT_COMMIT}, git_push=${GIT_PUSH}, apply_direct=${APPLY_DIRECT})"
  exit 0
fi

# Require a real delivery mechanism so we never report false success.
if [[ $APPLY_DIRECT -eq 0 && $GIT_PUSH -eq 0 ]] && ! command -v argocd >/dev/null 2>&1; then
  trap - ERR
  echo "[deploy-gitops] Error: No delivery mechanism available (neither --apply-direct, --git-push, nor 'argocd' CLI found). Nothing was deployed." >&2
  exit 1
fi

[[ -f "${CURRENT_FILE}" ]] && cp "${CURRENT_FILE}" "${PREV_FILE}"

sed -i -E "s/(newTag: ).*/\1${NEW_TAG}/" "${OVERLAY_DIR}/kustomization.yaml"

if [[ $GIT_COMMIT -eq 1 ]]; then
  git -C "${REPO_ROOT}" add "${OVERLAY_DIR}/kustomization.yaml"
  if ! git -C "${REPO_ROOT}" diff --cached --quiet; then
    git -C "${REPO_ROOT}" commit -m "chore(gitops): promote ${ENV_NAME} to ${NEW_TAG}"
  fi
fi

if [[ $GIT_PUSH -eq 1 ]]; then
  git -C "${REPO_ROOT}" push origin HEAD
fi

if [[ $APPLY_DIRECT -eq 1 ]]; then
  kubectl apply -k "${OVERLAY_DIR}"
  kubectl rollout status deployment/orders-api -n "${NS}" --timeout=90s
  kubectl rollout status deployment/inventory-worker -n "${NS}" --timeout=90s
  kubectl rollout status deployment/orders-web -n "${NS}" --timeout=90s
elif command -v argocd >/dev/null 2>&1; then
  argocd app sync "platform-${ENV_NAME}" --timeout 120
  argocd app wait "platform-${ENV_NAME}" --health --sync --timeout 120
fi

echo "{\"env\":\"${ENV_NAME}\",\"tag\":\"${NEW_TAG}\",\"deployed_at_utc\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" > "${CURRENT_FILE}"
echo "[deploy-gitops] Successfully deployed ${NEW_TAG} to ${ENV_NAME}."
