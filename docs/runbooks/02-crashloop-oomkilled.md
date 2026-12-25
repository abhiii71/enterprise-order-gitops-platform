# Runbook 02: CrashLoopBackOff, Readiness Failures & OOMKilled

## Symptoms
- Pod stuck in `CrashLoopBackOff`, `Error`, or `0/1 Running` (failing `/readyz`).
- Container termination reason shows `OOMKilled` (exit code `137`).

## Impact
- Reduced replica capacity, degraded latency, or complete outage if all replicas fail readiness.

## Diagnosis
1. Collect a redacted diagnostics bundle first:
   ```bash
   ./scripts/collect-diagnostics.sh --env <env>
   ```
2. Inspect pod termination reasons and previous container logs:
   ```bash
   kubectl describe pod -l app.kubernetes.io/name=orders-api -n platform-<env>
   kubectl logs -l app.kubernetes.io/name=orders-api -n platform-<env> --previous --tail=100
   kubectl logs -l app.kubernetes.io/name=inventory-worker -n platform-<env> --previous --tail=100
   ```
3. Check whether `/readyz` is failing due to DB or Redis:
   ```bash
   kubectl exec -n platform-<env> deploy/orders-api -- curl -i -s http://127.0.0.1:8000/readyz
   ```
   Remember: `/readyz` intentionally returns `503` if `db_pool` or `redis_client` is missing or unreachable — do **not** bypass it.

## Resolution
- **If exit code `137` (`OOMKilled`):**
  1. Increase memory `limits` (and proportionally `requests`) in `deploy/kustomize/overlays/<env>/` and commit via GitOps.
  2. Verify `platform-quota` in `quota-limitrange.yaml` has enough headroom.
- **If `db_uninitialized` / `db_unready` / `redis_unready`:**
  1. Local Kind: check `kubectl get pods -n platform-local` for `postgres` and `redis`, and verify `job/db-migrate` completed.
  2. AWS EKS: verify `ExternalSecret/platform-runtime-secrets` is `SecretSynced`, check RDS/ElastiCache security groups allow port `5432`/`6379` from EKS node SG, and verify Secrets Manager holds valid `DATABASE_URL` and `REDIS_URL`.
- **If startup fails on missing column/table:** run the `db-migrate` Job or `./scripts/migrate.sh`.

## Verification & Prevention
- Confirm `kubectl get pods -n platform-<env>` shows all pods `1/1 Running` with `0` recent restarts.
- Review memory usage in Grafana before adjusting HPA bounds.
