# Runbook 01: GitOps Sync Failures & Auto-Rollback

## Symptoms
- Alert `OrdersApiHighErrorRate` (`5xx > 5%` for 3m) fires.
- Argo CD Application (`platform-dev`, `platform-staging`, or `platform-prod`) shows `Degraded` or `OutOfSync`.
- `scripts/deploy-gitops.sh` exits non-zero and logs `Triggering auto-rollback...`.

## Impact
- New traffic may receive HTTP `503` or hit a broken container revision until rollback completes.

## Diagnosis
1. Inspect rollback audit history:
   ```bash
   cat .gitops-state/<env>/rollback-history.log
   cat .gitops-state/<env>/current.json
   ```
2. Check GitOps overlay vs cluster state:
   ```bash
   git log -n 5 --oneline deploy/kustomize/overlays/<env>/kustomization.yaml
   kubectl get pods,rs,events -n platform-<env> --sort-by='.lastTimestamp'
   kubectl rollout history deployment/orders-api -n platform-<env>
   ```
3. Check Argo CD sync status (if CLI is installed):
   ```bash
   argocd app get platform-<env>
   ```

## Resolution
1. Verify `deploy/kustomize/overlays/<env>/kustomization.yaml` points to the last known-good immutable tag (never `:latest`).
2. Trigger a declarative rollback that commits & pushes to Git so Argo CD `selfHeal: true` converges cleanly:
   ```bash
   ./scripts/rollback.sh --env <env> --reason "incident-rollback" --git-push
   ```
   > Never rely solely on `kubectl rollout undo` when Argo CD `selfHeal: true` is active — Argo CD will immediately revert the cluster back to the broken tag in Git.
3. Confirm rollout convergence:
   ```bash
   kubectl rollout status deployment/orders-api -n platform-<env> --timeout=90s
   kubectl rollout status deployment/inventory-worker -n platform-<env> --timeout=90s
   kubectl rollout status deployment/orders-web -n platform-<env> --timeout=90s
   ```

## Verification & Prevention
- Run `./scripts/smoke-test.sh` against the restored environment.
- Ensure CI Trivy, Conftest (`--all-namespaces`), and smoke tests pass on the fix PR before re-promoting.
