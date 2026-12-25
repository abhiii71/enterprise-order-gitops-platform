# Architecture, Trade-Offs & Interview Reference

This document lives inside the repository so you can review design decisions, Mermaid flows, and interview answers offline without leaving your editor.

## 1. End-to-End Request & Failure Recovery Flow

```mermaid
flowchart LR
    Client["Browser / Client"] --> Web["orders-web (nginx :8080 -> /api/* proxy)"]
    Web --> API["orders-api (FastAPI :8000)"]
    API -- "1. TX: Order + Outbox + Idempotency" --> DB[("PostgreSQL 16")]
    API -. "2. Best-effort Cache" .-> Cache[("Redis 7")]
    DB -- "3. SKIP LOCKED + Savepoint poll" --> Worker["inventory-worker"]
    Worker -- "4. Deduct Stock / CONFIRMED or REJECTED" --> DB
    Worker -- "5. Exhausted retries -> DLQ" --> DLQ[("dead_letter_events")]
    Worker -. "6. Invalidate Cache" .-> Cache
    API --> Logs["JSON Logs (correlation_id) + /metrics"]
    Worker --> Logs
```

## 2. Why Each Design Decision Was Made

- **Same-origin nginx proxy in `orders-web`:** The UI calls `/api/*`, which nginx proxies to `http://orders-api:8000/`. Identical behavior on localhost (`:3001`), Kind, and AWS EKS ALB — zero hardcoded `127.0.0.1` URLs and zero CORS mismatches.
- **Split `orders-api` and `inventory-worker`:** Fast HTTP intake stays decoupled from database row locks on `inventory_items`.
- **Separate `/healthz` from `/readyz`:** `/healthz` checks process liveness so orchestrators do not restart healthy containers during brief DB blips; `/readyz` strictly checks PostgreSQL, Redis, and drain state and returns `503` whenever a dependency is missing or unreachable.
- **No custom `signal.signal` overrides in FastAPI/Uvicorn:** Uvicorn handles `SIGTERM`/`SIGINT` natively, stops accepting new traffic, drains in-flight requests (`--timeout-graceful-shutdown 20`), and then executes FastAPI lifespan shutdown.
- **Transactional Outbox + `FOR UPDATE SKIP LOCKED` + Savepoint:** Writing the order and outbox row in one transaction avoids lost events; `SKIP LOCKED` allows multiple workers without double-deducting stock; nesting a savepoint (`async with conn.transaction()`) inside the `try:` block ensures a single poison payload rolls back only its own attempt so retry/DLQ writes still commit cleanly.
- **`correlation_id` end-to-end:** Propagated from `X-Request-ID` through `orders-api` JSON logs, the `orders` table, outbox event payload, and `inventory-worker` JSON logs.
- **Expand-and-Contract SQL Migrations:** Nullable columns (`customer_name`, `correlation_id`, and `customer_email` in v2) let `v1` and `v2` coexist safely during rolling upgrades and instant rollbacks.
- **Kustomize Components (`local-data-layer` vs `external-secrets`):** Local Kind runs self-contained PostgreSQL + Redis + local `Secret`. AWS overlays (`dev`, `staging`, `prod`) use `ExternalSecret` pulling from AWS Secrets Manager — Argo CD never overwrites live secrets with placeholders.
- **Argo CD `ignoreDifferences` for HPA:** Telling Argo CD to ignore `/spec/replicas` with `RespectIgnoreDifferences=true` prevents GitOps and HPA from fighting over replica counts.
- **CI Conftest (`--all-namespaces`) + In-Cluster Kyverno:** Shift-left PR policy gates plus runtime admission enforcement.
- **Declarative GitOps Rollback with `--git-push`:** `scripts/rollback.sh` restores `previous_known_good.json` inside the Kustomize overlay and pushes to Git so Argo CD `selfHeal: true` converges cleanly.
