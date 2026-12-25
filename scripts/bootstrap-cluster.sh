#!/usr/bin/env bash
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-enterprise-order-platform}"
DRY_RUN=0
INSTALL_ARGOCD=1
APPLY_APPS=1
LOCAL_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cluster-name) CLUSTER_NAME="$2"; shift 2 ;;
    --skip-argocd) INSTALL_ARGOCD=0; shift ;;
    --skip-apps) APPLY_APPS=0; shift ;;
    --local-only) LOCAL_ONLY=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

for cmd in docker kubectl kind; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "[bootstrap] Missing required CLI: ${cmd}" >&2
    exit 1
  fi
done

if [[ $DRY_RUN -eq 1 ]]; then
  echo "[dry-run] Would create Kind cluster '${CLUSTER_NAME}', namespaces, Argo CD (install=${INSTALL_ARGOCD}), apply gitops/argocd (apply_apps=${APPLY_APPS}), local_only=${LOCAL_ONLY}"
  exit 0
fi

if ! kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
  kind create cluster --name "${CLUSTER_NAME}" --wait 60s
fi

kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null
for ns in platform-local platform-dev platform-staging platform-prod argocd; do
  kubectl create namespace "${ns}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
done

if [[ $INSTALL_ARGOCD -eq 1 ]]; then
  echo "[bootstrap] Installing Argo CD..."
  kubectl apply --server-side --force-conflicts -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml >/dev/null
  kubectl rollout status deployment/argocd-server -n argocd --timeout=180s
fi

if [[ $LOCAL_ONLY -eq 1 ]]; then
  echo "[bootstrap] Building and loading local images into Kind..."
  for svc in orders-api inventory-worker orders-web; do
    docker build -t "${svc}:v1.0.0" "${REPO_ROOT}/app/${svc}"
    kind load docker-image "${svc}:v1.0.0" --name "${CLUSTER_NAME}"
  done
  echo "[bootstrap] Applying self-contained local overlay (with Postgres, Redis, migrate Job, web, api, worker)..."
  kubectl apply -k "${REPO_ROOT}/deploy/kustomize/overlays/local"
  kubectl wait --for=condition=complete job/db-migrate -n platform-local --timeout=120s || true
  kubectl rollout status deployment/orders-api -n platform-local --timeout=120s
  kubectl rollout status deployment/inventory-worker -n platform-local --timeout=120s
  kubectl rollout status deployment/orders-web -n platform-local --timeout=120s
fi

if [[ $APPLY_APPS -eq 1 && $LOCAL_ONLY -eq 0 ]]; then
  echo "[bootstrap] Applying Argo CD AppProject and Application manifests..."
  kubectl apply -f "${REPO_ROOT}/gitops/argocd/appproject-platform.yaml"
  for app in "${REPO_ROOT}"/gitops/argocd/application-*.yaml; do
    kubectl apply -f "$app"
  done
fi

# Conditionally apply optional add-ons when CRDs exist in the cluster.
if kubectl get crd clusterpolicies.kyverno.io >/dev/null 2>&1; then
  echo "[bootstrap] Kyverno CRD detected — applying admission policies..."
  kubectl apply -f "${REPO_ROOT}/deploy/policies/kyverno-clusterpolicies.yaml"
else
  echo "[bootstrap] Note: Kyverno CRDs not installed; skipping kyverno-clusterpolicies.yaml."
fi

if kubectl get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1; then
  echo "[bootstrap] Prometheus Operator CRD detected — applying ServiceMonitor & alerts..."
  kubectl apply -f "${REPO_ROOT}/deploy/observability/servicemonitor-alerts.yaml"
else
  echo "[bootstrap] Note: Prometheus Operator CRDs not installed; skipping servicemonitor-alerts.yaml."
fi

echo "[bootstrap] Cluster '${CLUSTER_NAME}' ready."
