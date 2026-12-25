# Application Deep-Dive Guide — What, Why & How It Works

This README focuses strictly on **the application itself** (`orders-web`, `orders-api`, `inventory-worker`, PostgreSQL, and Redis). If you want the full DevOps / GitOps / Terraform / AWS platform guide, see the [root README](../README.md).

---

## Table of Contents

1. [What Does This Application Do?](#1-what-does-this-application-do)
2. [Why 3 Services + Postgres + Redis?](#2-why-3-services--postgres--redis)
3. [Step-by-Step: What Happens When You Click "Place Order"](#3-step-by-step-what-happens-when-you-click-place-order)
4. [Service 1: `orders-web` (Frontend + Reverse Proxy)](#4-service-1-orders-web-frontend--reverse-proxy)
5. [Service 2: `orders-api` (HTTP API & Resilience Layer)](#5-service-2-orders-api-http-api--resilience-layer)
6. [Service 3: `inventory-worker` (Async Outbox Consumer)](#6-service-3-inventory-worker-async-outbox-consumer)
7. [Database Schema & Why Every Table Exists](#7-database-schema--why-every-table-exists)
8. [Redis Caching Strategy](#8-redis-caching-strategy)
9. [Dockerfiles & Container Hardening (Line-by-Line Why)](#9-dockerfiles--container-hardening-line-by-line-why)
10. [Environment Variables Reference](#10-environment-variables-reference)
11. [Image Tagging Strategy: `v1.0.0` vs `sha-<commit>` vs `:latest`](#11-image-tagging-strategy-v100-vs-sha-commit-vs-latest)
12. [What Breaks If You Remove Each Safeguard?](#12-what-breaks-if-you-remove-each-safeguard)

---

## 1. What Does This Application Do?

It is an **Order & Inventory Platform**:
1. A user submits an order (`sku`, `quantity`, `customer_name`) from a web UI or HTTP client.
2. The API validates the request, prevents duplicate orders on retries, stores the order safely as `PENDING`, and queues an event **in the same database transaction**.
3. A background worker picks up that event asynchronously, checks inventory stock, deducts stock if available, and marks the order `CONFIRMED` (or `REJECTED` if out of stock).
4. If something crashes or a malformed event lands in the queue, retries happen with exponential backoff and poison messages go to a Dead-Letter Queue (`dead_letter_events`) without blocking healthy orders.

Two sample SKUs are pre-seeded by `db/migrations/001_initial_schema.sql`:
- `SKU-WIDGET-01` -> `100` in stock (good for normal `CONFIRMED` orders)
- `SKU-GADGET-02` -> `5` in stock (try ordering `99` to see `REJECTED / OUT_OF_STOCK`)

---

## 2. Why 3 Services + Postgres + Redis?

```mermaid
flowchart LR
    Browser["User Browser"] --> Web["orders-web<br/>(nginx :8080)"]
    Web -- "/api/* -> orders-api:8000/*" --> API["orders-api<br/>(FastAPI :8000)"]
    API -- "Write: order + outbox + idempotency<br/>(single atomic TX)" --> PG[("PostgreSQL 16<br/>Source of Truth")]
    API -. "Best-effort cache" .-> Redis[("Redis 7<br/>Fast Cache")]
    Worker["inventory-worker<br/>(Python async loop)"] -- "Poll outbox (SKIP LOCKED)<br/>Deduct stock & update order" --> PG
    Worker -. "Delete stale cache key" .-> Redis
```

| Component | Technology | Why We Use It Instead of a Monolith |
| --- | --- | --- |
| `orders-web` | Static HTML/JS + `nginx-unprivileged` | Serves UI fast and reverse-proxies `/api/*` to `orders-api:8000` on the same origin (zero CORS breakage across localhost, Kind, and AWS ALB). |
| `orders-api` | Python 3.12 + FastAPI + Uvicorn + `asyncpg` | Fast async HTTP intake. It **never** holds inventory row locks while waiting on clients, keeping latency low even during spikes. |
| `inventory-worker` | Python 3.12 + `asyncpg` + `redis.asyncio` | Isolates stock deduction, retries, and dead-letter handling from user-facing HTTP requests. You can scale workers independently or pause them without taking down order intake. |
| PostgreSQL 16 | Relational DB (ACID transactions) | Single source of truth. Guarantees `orders`, `outbox_events`, and `idempotency_keys` succeed or fail **together**. |
| Redis 7 | In-memory key-value store | Optional speed-up for `GET /v1/orders/{id}` reads once orders reach a final state (`CONFIRMED` / `REJECTED`). Not required to be durable because Postgres holds the truth. |

---

## 3. Step-by-Step: What Happens When You Click "Place Order"

1. **Browser -> `orders-web` (`POST /api/v1/orders`)**
   - `index.html` sends `{ sku, quantity, customer_name }` plus an `Idempotency-Key: ui-<timestamp>` header.
2. **`orders-web` nginx proxy -> `orders-api` (`POST /v1/orders`)**
   - `nginx.conf` strips the `/api/` prefix (`proxy_pass http://orders-api:8000/;`), attaches `X-Request-ID`, and forwards the request to `orders-api`.
3. **`obs_middleware` in `orders-api/src/main.py`**
   - Reads `X-Request-ID` (or generates a UUID) and stores it in a Python `contextvars.ContextVar` so **every single log line** emitted during that request carries `"correlation_id"`.
   - Increments Prometheus counters (`platform_http_requests_total`, `latency_ms_sum`, and `platform_http_errors_total` on 5xx).
   - Echoes `X-Request-ID` back in the response headers.
4. **Circuit Breaker & DB check**
   - If the database failed repeatedly (`>= 5` times), the circuit breaker opens for `15s` and fails fast with HTTP `503 circuit_breaker_open` instead of piling up slow timeouts.
5. **Single Atomic PostgreSQL Transaction (`async with conn.transaction()`)**
   - Computes SHA-256 hash of the request payload.
   - If `Idempotency-Key` already exists:
     - Same payload hash -> immediately replays the saved `201` response (zero duplicate order!).
     - Different payload hash -> returns `409 Conflict` (`idempotency_payload_mismatch`).
   - Checks `inventory_items` to confirm `sku` exists (`404 sku_not_found` if not).
   - Inserts into `orders` (`status = 'PENDING'`, with `correlation_id`).
   - Inserts into `outbox_events` (`event_type = 'ORDER_CREATED'`, `status = 'NEW'`, including `correlation_id`).
   - Inserts into `idempotency_keys` (if header was supplied).
   - Commits all 3 writes atomically!
6. **Best-effort Redis cache write + `201 Created`**
   - Stores `order:{id}` in Redis with a 60s TTL. If Redis blips during this write, it logs a warning and still returns `201` because Postgres already persisted the order.
7. **`inventory-worker` picks up the event**
   - Polls `outbox_events` using `FOR UPDATE SKIP LOCKED` so multiple worker pods never process the same event twice.
   - Opens a **nested savepoint** (`async with conn.transaction():`) inside the `try:` block.
   - Reads `correlation_id` from the payload so worker logs link straight back to the HTTP request!
   - Executes conditional stock deduction:
     ```sql
     UPDATE inventory_items
     SET available_qty = available_qty - $1, updated_at = NOW()
     WHERE sku = $2 AND available_qty >= $1
     RETURNING available_qty
     ```
     - Row returned -> marks order `CONFIRMED`.
     - No row returned -> marks order `REJECTED` with `failure_reason = 'OUT_OF_STOCK'`.
   - Marks `outbox_events` row `COMPLETED` and deletes `order:{id}` from Redis so the next `GET` fetches the fresh status.
8. **Browser polls `GET /api/v1/orders/{order_id}`**
   - `orders-web` polls every `750ms` (up to 6 times) until `status !== "PENDING"` and updates the response box to `CONFIRMED` or `REJECTED`.

---

## 4. Service 1: `orders-web` (Frontend + Reverse Proxy)

Files:
- [`orders-web/index.html`](orders-web/index.html) — Minimal UI displaying the live version badge from `/api/healthz`, order form, JSON output, and tool links (hides `localhost`-only Prometheus/Grafana/Dependency-Track links when deployed to a real domain).
- [`orders-web/nginx.conf`](orders-web/nginx.conf) — Listens on port `8080` (non-root!), serves `/`, exposes `/healthz` for Kubernetes probes, and proxies `/api/*` -> `http://orders-api:8000/`.
- [`orders-web/Dockerfile`](orders-web/Dockerfile) — Built on `nginxinc/nginx-unprivileged:alpine-slim`, runs as UID `101:101`.

**Why reverse-proxy through nginx instead of calling `http://localhost:8000` from JavaScript?**
- In the browser, `localhost` always means **the user's laptop**, not your AWS server!
- By calling relative `/api/...`, nginx forwards traffic inside Docker/Kubernetes over internal DNS (`http://orders-api:8000/`). Zero hardcoded URLs, zero browser CORS errors, and AWS ALB doesn't need to rewrite `/api` paths!

---

## 5. Service 2: `orders-api` (HTTP API & Resilience Layer)

File: [`orders-api/src/main.py`](orders-api/src/main.py)

Key building blocks and **why** each exists:
- **FastAPI `lifespan` (no custom `signal.signal`):** Uvicorn installs its own `SIGTERM`/`SIGINT` handlers to stop accepting new requests and drain in-flight ones (`--timeout-graceful-shutdown 20`). Overriding `signal.signal` breaks graceful shutdown and causes Kubernetes to force-kill the pod (`SIGKILL`).
- **`ensure_dependencies()`:** Connects to PostgreSQL (`asyncpg.create_pool`) and pings Redis (`aioredis.from_url` is lazy, so we explicitly `ping()`). If a dependency wasn't ready at startup, it logs clearly and retries later under an `asyncio.Lock` — without lying about readiness.
- **Strict `/healthz` vs `/readyz`:**
  - `/healthz` (Liveness): Returns `200` as long as the Python process is running (`503` when shutting down). Keeps orchestrators from endlessly restarting healthy pods during a brief DB blip.
  - `/readyz` (Readiness): Runs `SELECT 1` on Postgres and `PING` on Redis. If **either** client is `None` or unreachable (or `CHAOS_FORCE_FAIL_READY=true`), it returns **`503`** so Load Balancers / Kubernetes stop sending traffic to that pod until dependencies recover.
- **`retry_with_backoff()`:** Retries transient DB/network errors up to 3 times with exponential backoff + random jitter (`0.2s -> 0.4s -> ... + random`) to avoid "thundering herd" storms.
- **`CircuitBreaker`:** Opens after 5 consecutive persistence failures and fails fast with `503` for 15 seconds so Postgres can recover instead of getting hammered.
- **`JsonFormatter` + `correlation_id_ctx`:** Emits machine-readable JSON logs containing `timestamp`, `level`, `service`, `version`, `correlation_id`, and `message`.
- **`/v1/debug/fail`:** Returns `404` unless `ENABLE_DEBUG_ENDPOINTS=true` (so chaos drills work locally/in `dev`, never publicly exposed in `staging`/`prod`).

---

## 6. Service 3: `inventory-worker` (Async Outbox Consumer)

File: [`inventory-worker/src/worker.py`](inventory-worker/src/worker.py)

Key building blocks and **why** each exists:
- **Transactional Outbox polling with `FOR UPDATE SKIP LOCKED`:**
  - Why not publish directly to a queue from `orders-api`? Dual writes fail! If Postgres commits and the queue publish crashes, you lose the order event forever.
  - Writing to `outbox_events` inside the **same** Postgres transaction makes losing an event impossible.
  - `SKIP LOCKED` lets 2, 5, or 20 worker replicas poll concurrently without waiting on each other or double-deducting inventory.
- **Nested Savepoint (`async with conn.transaction():` inside `try:`):**
  - In PostgreSQL, **any** error inside a transaction puts the entire transaction into `aborted` state — every subsequent SQL statement fails!
  - By running payload parsing + stock update inside a **savepoint**, if a bad/poison message throws (`KeyError`, `ValueError`, SQL error), Postgres rolls back **only the savepoint**. The outer transaction stays healthy so the `RETRY` or `DEAD_LETTER` update commits!
- **Exponential backoff + Dead-Letter Queue (`dead_letter_events`):**
  - Failed events wait `(2^attempts) + jitter` seconds before retrying.
  - After `MAX_EVENT_ATTEMPTS` (default `3`), the event moves to `dead_letter_events`, `outbox_events.status` becomes `DEAD_LETTER`, and `orders.status` becomes `FAILED` (`DLQ_EXHAUSTED`). One poison message never blocks the queue!
- **Resilient startup (`_connect_with_retry`):** Retries connecting to Postgres & Redis with backoff rather than immediately crash-looping.
- **Clean shutdown (`loop.add_signal_handler` + `asyncio.Event`):** Wakes up immediately on `SIGTERM` instead of waiting inside `sleep()`.

---

## 7. Database Schema & Why Every Table Exists

Files: [`../db/migrations/001_initial_schema.sql`](../db/migrations/001_initial_schema.sql), [`../db/migrations/002_expand_orders_audit.sql`](../db/migrations/002_expand_orders_audit.sql)

| Table | Purpose | Key Constraint / Design Choice |
| --- | --- | --- |
| `inventory_items` | Current SKU stock levels | `CHECK (available_qty >= 0)` makes negative inventory physically impossible even under bugs. |
| `orders` | Order lifecycle & audit | `status` moves `PENDING -> CONFIRMED / REJECTED / FAILED`; nullable `correlation_id` added via expand-and-contract (`002_expand_orders_audit.sql`). |
| `idempotency_keys` | Duplicate-request guard | Primary key `idempotency_key` + `request_hash` (SHA-256) + saved `response_body` (`JSONB`). |
| `outbox_events` | Durable async work queue | Tracks `status` (`NEW`, `RETRY`, `COMPLETED`, `DEAD_LETTER`), `attempts`, `next_retry_at`, and `last_error`. |
| `dead_letter_events` | Quarantine for poison events | Preserves failing `payload` (`JSONB`) and `error_message` for SRE inspection & replay. |
| `schema_migrations` | Tracks applied SQL files | Guarantees migrations run exactly once and in order (`ON_ERROR_STOP=1`). |

**Why Expand-and-Contract Migrations?**
Always add new columns as **nullable** first (`002_expand_orders_audit.sql`). That way `v1` pods (which don't know about the new column) and `v2` pods (which write to it) can run side-by-side during rolling deployments and instant rollbacks!

---

## 8. Redis Caching Strategy

- **Write-through on order creation** (`orders-api`): Best-effort `SET order:{id}` with 60s TTL.
- **Read-aside on `GET /v1/orders/{id}`**: Only serves from Redis when `status != "PENDING"` so callers never get stuck seeing a stale `PENDING` response if the worker just confirmed it.
- **Invalidation on update** (`inventory-worker`): Deletes `order:{id}` immediately after committing `CONFIRMED` / `REJECTED` / `DEAD_LETTER`.
- **Failure behavior:** Cache read/write errors degrade gracefully to PostgreSQL (logged as warnings). `/readyz`, however, *does* check Redis so operators know when the cache layer is down.

---

## 9. Dockerfiles & Container Hardening (Line-by-Line Why)

Both Python Dockerfiles (`orders-api` and `inventory-worker`) use **multi-stage builds**:
1. **Builder stage (`AS builder`):** Compiles Python wheels into `/wheels`.
2. **Runtime stage (`AS runtime`):** Copies **only** the compiled wheels + `src/` into a clean `python:3.12-slim` image (with `apt-get upgrade -y`) — no compilers, no pip cache, smaller image, zero Trivy CRITICAL CVEs.
3. **Non-root user (`USER 10001:10001` for Python, `USER 101:101` for nginx):** If an attacker exploits the app, they don't get root inside the container.
4. **Kubernetes securityContext:** `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities: drop: ["ALL"]`, `seccompProfile: RuntimeDefault`, with `emptyDir` mounted strictly for `/tmp` (and nginx cache/run dirs).
5. **Security-patched base images** (`python:3.12-slim` + `apt-get upgrade -y`, `nginxinc/nginx-unprivileged:alpine-slim`, `postgres:16.6-alpine`, `redis:7.4.1-alpine`) — all 3 app images verified `0` CRITICAL CVEs in Trivy.

---

## 10. Environment Variables Reference

| Variable | Used By | Default | Purpose |
| --- | --- | --- | --- |
| `APP_VERSION` | API, Worker | `v1.0.0` | Displayed in `/healthz`, UI badge, and JSON logs. |
| `LOG_LEVEL` | API, Worker | `INFO` | Standard Python log level (`DEBUG`, `INFO`, `WARNING`, `ERROR`). |
| `DATABASE_URL` | API, Worker, Migrate | `postgresql://...@localhost:5432/orders_db` | PostgreSQL DSN (from Secrets Manager in AWS via ESO). |
| `REDIS_URL` | API, Worker | `redis://localhost:6379/0` | Redis URL (`rediss://` TLS in AWS ElastiCache). |
| `CORS_ALLOW_ORIGINS` | API | `http://127.0.0.1:3001,http://localhost:3001` | Comma-separated allowed browser origins. |
| `ENABLE_DEBUG_ENDPOINTS` | API | `false` | Enables `/v1/debug/fail` (`true` locally & in `dev` only!). |
| `CHAOS_FORCE_FAIL_READY` | API | `false` | Forces `/readyz` to return `503` for resilience drills. |
| `MAX_EVENT_ATTEMPTS` | Worker | `3` | Retry attempts before sending an outbox event to DLQ. |
| `CIRCUIT_BREAKER_FAILURE_THRESHOLD` | API | `5` | Consecutive failures before opening circuit breaker. |
| `CIRCUIT_BREAKER_RESET_SECONDS` | API | `15.0` | Cooldown before allowing traffic through again. |

---

## 11. Image Tagging Strategy: `v1.0.0` vs `sha-<commit>` vs `:latest`

You noticed `v1.0.0-sha-0000000` earlier — **good catch!** Here is why that placeholder was wrong and how real teams tag container images:

| Tag Style | Example | Good or Bad? | When to Use |
| --- | --- | --- | --- |
| `:latest` | `orders-api:latest` | **Never use in K8s/GitOps** | Mutable — two pulls can return different code, breaks rollbacks, and blocked by our OPA/Kyverno policies. |
| Fake SHA placeholder | `orders-api:v1.0.0-sha-0000000` | **Bad (replaced!)** | Doesn't exist in any registry (`ImagePullBackOff`) and looks like a real commit SHA when it isn't. |
| **Semantic release tag** | `orders-api:v1.0.0` | **Good (used in baseline manifests now)** | Matches `git tag v1.0.0` and `docker-compose.yml`. Clean, human-readable baseline until CI publishes commit-pinned builds. |
| **Real Git SHA tag** | `orders-api:v1.0.0-sha-e53bc55ba601` | **Best for CI/CD & AWS ECR (immutable!)** | Automatically generated by GitHub Actions using the **real** `${GITHUB_SHA::12}`, pushed to Amazon ECR (which enforces `image_tag_mutability = "IMMUTABLE"`), and committed into `deploy/kustomize/overlays/dev/kustomization.yaml`. |

In short:
- **Never** leave `sha-0000000` or `:latest`.
- Use **`v1.0.0`** as the clean baseline tag in Git (now done across `base/` and `local`/`dev`/`staging`/`prod` overlays).
- Let **CI/CD** replace `newName`/`newTag` with `<ecr-registry>/<svc>:<version>-sha-<real-GITHUB_SHA>` every time you push to `main` or tag a release!

---

## 12. What Breaks If You Remove Each Safeguard?

| Remove This | What Breaks in Production |
| --- | --- |
| `Idempotency-Key` | User double-clicks or network retries create **duplicate orders** and double-deduct stock. |
| `outbox_events` table | DB write succeeds but queue publish fails -> **paid orders never ship**. |
| `FOR UPDATE SKIP LOCKED` | Scaling to 2+ workers causes lock contention or **double stock deduction**. |
| Nested savepoint in `worker.py` | **One bad JSON message** aborts the transaction and stalls retries/DLQ forever. |
| Strict `/readyz` check | Broken pods stay in Load Balancer rotation and serve **100% errors** to users. |
| Uvicorn native `SIGTERM` | Pods ignore shutdown, drop in-flight requests, and wait 30s until `SIGKILL`. |
| `CHECK (available_qty >= 0)` | Race/bug lets inventory go negative (**overselling**). |
| `nginx` `/api/*` proxy | UI works on your laptop (`127.0.0.1`) and **completely breaks on AWS**. |
