import asyncio
import contextvars
import datetime
import hashlib
import json
import logging
import os
import random
import sys
import time
import uuid
from contextlib import asynccontextmanager

import asyncpg
import redis.asyncio as aioredis
from fastapi import FastAPI, Header, HTTPException, Request, Response
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel, Field

SERVICE_NAME = os.getenv("SERVICE_NAME", "orders-api")
APP_VERSION = os.getenv("APP_VERSION", "v1.0.0")
DATABASE_URL = os.getenv("DATABASE_URL", "postgresql://orders_app:orders_pass_local@localhost:5432/orders_db")
REDIS_URL = os.getenv("REDIS_URL", "redis://localhost:6379/0")
CHAOS_FORCE_FAIL_READY = os.getenv("CHAOS_FORCE_FAIL_READY", "false").lower() == "true"
ENABLE_DEBUG_ENDPOINTS = os.getenv("ENABLE_DEBUG_ENDPOINTS", "false").lower() == "true"
CORS_ALLOW_ORIGINS = [
    origin.strip()
    for origin in os.getenv(
        "CORS_ALLOW_ORIGINS",
        "http://127.0.0.1:3001,http://localhost:3001",
    ).split(",")
    if origin.strip()
]

correlation_id_ctx: contextvars.ContextVar[str] = contextvars.ContextVar("correlation_id", default="-")

shutting_down = False
metrics = {
    "requests_total": 0,
    "errors_total": 0,
    "retries_total": 0,
    "cb_trips_total": 0,
    "latency_ms_sum": 0.0,
}


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        payload = {
            "timestamp": datetime.datetime.now(datetime.timezone.utc).isoformat(),
            "level": record.levelname,
            "service": SERVICE_NAME,
            "version": APP_VERSION,
            "correlation_id": correlation_id_ctx.get(),
            "message": record.getMessage(),
        }
        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)
        return json.dumps(payload)


logger = logging.getLogger(SERVICE_NAME)
logger.setLevel(os.getenv("LOG_LEVEL", "INFO").upper())
logger.handlers.clear()
_h = logging.StreamHandler(sys.stdout)
_h.setFormatter(JsonFormatter())
logger.addHandler(_h)
logger.propagate = False

db_pool: asyncpg.Pool | None = None
redis_client: aioredis.Redis | None = None
_init_lock = asyncio.Lock()


class OrderRequest(BaseModel):
    sku: str = Field(..., min_length=1, max_length=64)
    quantity: int = Field(..., gt=0, le=1000)
    customer_name: str | None = Field(default=None, max_length=128)


class CircuitBreaker:
    def __init__(self, threshold: int = 5, reset_seconds: float = 15.0):
        self.threshold = threshold
        self.reset_seconds = reset_seconds
        self.failures = 0
        self.opened_at: float | None = None

    def allow(self) -> bool:
        if self.opened_at is None:
            return True
        return (time.monotonic() - self.opened_at) >= self.reset_seconds

    def record_success(self) -> None:
        self.failures = 0
        self.opened_at = None

    def record_failure(self) -> None:
        self.failures += 1
        if self.failures >= self.threshold:
            self.opened_at = time.monotonic()
            metrics["cb_trips_total"] += 1


cb = CircuitBreaker(
    threshold=int(os.getenv("CIRCUIT_BREAKER_FAILURE_THRESHOLD", "5")),
    reset_seconds=float(os.getenv("CIRCUIT_BREAKER_RESET_SECONDS", "15.0")),
)


RETRY_MAX_ATTEMPTS = int(os.getenv("RETRY_MAX_ATTEMPTS", "3"))
RETRY_BASE_DELAY_SECONDS = float(os.getenv("RETRY_BASE_DELAY_SECONDS", "0.2"))


async def retry_with_backoff(coro_fn, max_attempts: int = RETRY_MAX_ATTEMPTS, base_delay: float = RETRY_BASE_DELAY_SECONDS):
    for attempt in range(1, max_attempts + 1):
        try:
            return await coro_fn()
        except (TimeoutError, ConnectionError, OSError, asyncpg.PostgresError):
            if attempt == max_attempts:
                raise
            metrics["retries_total"] += 1
            delay = min(3.0, base_delay * (2 ** (attempt - 1))) + random.uniform(0, 0.1)
            await asyncio.sleep(delay)


async def ensure_dependencies() -> None:
    """Connect (or reconnect) to PostgreSQL and Redis without masking failures."""
    global db_pool, redis_client
    async with _init_lock:
        if db_pool is None:
            try:
                db_pool = await asyncpg.create_pool(
                    DATABASE_URL,
                    min_size=int(os.getenv("DB_POOL_MIN_SIZE", "1")),
                    max_size=int(os.getenv("DB_POOL_MAX_SIZE", "10")),
                    command_timeout=float(os.getenv("DB_COMMAND_TIMEOUT_SECONDS", "5.0")),
                )
                logger.info("Connected to PostgreSQL pool")
            except Exception as exc:
                logger.error(f"PostgreSQL pool initialization failed: {type(exc).__name__}: {exc}")
                db_pool = None

        if redis_client is None:
            candidate = None
            try:
                candidate = aioredis.from_url(
                    REDIS_URL,
                    socket_timeout=float(os.getenv("REDIS_TIMEOUT_SECONDS", "2.0")),
                    socket_connect_timeout=float(os.getenv("REDIS_TIMEOUT_SECONDS", "2.0")),
                )
                await candidate.ping()
                redis_client = candidate
                logger.info("Connected to Redis")
            except Exception as exc:
                logger.error(f"Redis initialization failed: {type(exc).__name__}: {exc}")
                if candidate is not None:
                    try:
                        await candidate.aclose()
                    except Exception:
                        pass
                redis_client = None


@asynccontextmanager
async def lifespan(_app: FastAPI):
    global db_pool, redis_client, shutting_down
    shutting_down = False
    logger.info(f"Starting {SERVICE_NAME} version={APP_VERSION} debug_endpoints={ENABLE_DEBUG_ENDPOINTS}")
    await ensure_dependencies()
    yield
    # Uvicorn handles SIGTERM/SIGINT and stops accepting new requests before running shutdown.
    shutting_down = True
    logger.warning("Shutting down; closing database and Redis connections")
    if db_pool is not None:
        await db_pool.close()
        db_pool = None
    if redis_client is not None:
        await redis_client.aclose()
        redis_client = None
    logger.info("Shutdown complete")


app = FastAPI(title="Enterprise Orders API", version=APP_VERSION, lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=CORS_ALLOW_ORIGINS,
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.middleware("http")
async def obs_middleware(request: Request, call_next):
    start = time.monotonic()
    req_id = request.headers.get("X-Request-ID") or str(uuid.uuid4())
    token = correlation_id_ctx.set(req_id)
    metrics["requests_total"] += 1
    try:
        if shutting_down and request.url.path not in ("/healthz", "/metrics"):
            return Response(content='{"detail":"shutting down"}', status_code=503, media_type="application/json")
        response = await call_next(request)
        elapsed_ms = (time.monotonic() - start) * 1000.0
        metrics["latency_ms_sum"] += elapsed_ms
        if response.status_code >= 500:
            metrics["errors_total"] += 1
        response.headers["X-Request-ID"] = req_id
        logger.info(f"{request.method} {request.url.path} status={response.status_code} duration_ms={elapsed_ms:.2f}")
        return response
    finally:
        correlation_id_ctx.reset(token)


@app.get("/healthz")
async def healthz():
    if shutting_down:
        raise HTTPException(status_code=503, detail="shutting_down")
    return {"status": "alive", "service": SERVICE_NAME, "version": APP_VERSION}


@app.get("/readyz")
async def readyz():
    if shutting_down or CHAOS_FORCE_FAIL_READY:
        raise HTTPException(status_code=503, detail="not_ready")

    if db_pool is None or redis_client is None:
        await ensure_dependencies()

    checks = {}
    if db_pool is None:
        raise HTTPException(status_code=503, detail="db_uninitialized")
    try:
        async with db_pool.acquire() as conn:
            await conn.fetchval("SELECT 1")
        checks["db"] = "ok"
    except Exception as exc:
        logger.error(f"Readiness check failed for db: {type(exc).__name__}")
        raise HTTPException(status_code=503, detail="db_unready")

    if redis_client is None:
        raise HTTPException(status_code=503, detail="redis_uninitialized")
    try:
        await redis_client.ping()
        checks["redis"] = "ok"
    except Exception as exc:
        logger.error(f"Readiness check failed for redis: {type(exc).__name__}")
        raise HTTPException(status_code=503, detail="redis_unready")

    return {"status": "ready", "checks": checks}


@app.get("/metrics")
async def prometheus_metrics():
    body = (
        f"platform_http_requests_total {metrics['requests_total']}\n"
        f"platform_http_errors_total {metrics['errors_total']}\n"
        f"platform_dependency_retries_total {metrics['retries_total']}\n"
        f"platform_circuit_breaker_trips_total {metrics['cb_trips_total']}\n"
        f"platform_http_request_duration_ms_sum {metrics['latency_ms_sum']:.2f}\n"
        f"platform_http_request_duration_ms_count {metrics['requests_total']}\n"
    )
    return Response(content=body, media_type="text/plain")


@app.post("/v1/orders", status_code=201)
async def create_order(
    payload: OrderRequest,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    if not cb.allow():
        raise HTTPException(status_code=503, detail="circuit_breaker_open")
    if db_pool is None:
        await ensure_dependencies()
    if db_pool is None:
        raise HTTPException(status_code=503, detail="db_unavailable")

    corr_id = correlation_id_ctx.get()
    req_hash = hashlib.sha256(payload.model_dump_json().encode()).hexdigest()

    async def _tx():
        async with db_pool.acquire() as conn:
            async with conn.transaction():
                if idempotency_key:
                    row = await conn.fetchrow(
                        "SELECT request_hash, response_code, response_body FROM idempotency_keys WHERE idempotency_key = $1",
                        idempotency_key,
                    )
                    if row:
                        if row["request_hash"] != req_hash:
                            raise HTTPException(status_code=409, detail="idempotency_payload_mismatch")
                        return json.loads(row["response_body"])

                sku_row = await conn.fetchrow("SELECT sku FROM inventory_items WHERE sku = $1", payload.sku)
                if not sku_row:
                    raise HTTPException(status_code=404, detail="sku_not_found")

                order_id = str(uuid.uuid4())
                await conn.execute(
                    "INSERT INTO orders (id, sku, quantity, customer_name, status, correlation_id) "
                    "VALUES ($1, $2, $3, $4, 'PENDING', $5)",
                    order_id, payload.sku, payload.quantity, payload.customer_name, corr_id,
                )
                event_payload = json.dumps({
                    "order_id": order_id,
                    "sku": payload.sku,
                    "quantity": payload.quantity,
                    "correlation_id": corr_id,
                })
                await conn.execute(
                    "INSERT INTO outbox_events (id, event_type, payload, status) VALUES ($1, 'ORDER_CREATED', $2::jsonb, 'NEW')",
                    str(uuid.uuid4()), event_payload,
                )
                resp_body = {
                    "order_id": order_id,
                    "sku": payload.sku,
                    "quantity": payload.quantity,
                    "customer_name": payload.customer_name,
                    "status": "PENDING",
                    "correlation_id": corr_id,
                }
                if idempotency_key:
                    await conn.execute(
                        "INSERT INTO idempotency_keys (idempotency_key, request_hash, order_id, response_code, response_body) "
                        "VALUES ($1, $2, $3, 201, $4::jsonb)",
                        idempotency_key, req_hash, order_id, json.dumps(resp_body),
                    )
                return resp_body

    try:
        result = await retry_with_backoff(_tx)
        cb.record_success()
        if redis_client is not None:
            try:
                await redis_client.set(f"order:{result['order_id']}", json.dumps(result), ex=60)
            except Exception as exc:
                logger.warning(f"Best-effort Redis cache write failed: {type(exc).__name__}")
        logger.info(f"Created order id={result['order_id']} sku={payload.sku} qty={payload.quantity}")
        return result
    except HTTPException:
        raise
    except Exception as exc:
        cb.record_failure()
        logger.error(f"Order persistence failed: {type(exc).__name__}: {exc}")
        raise HTTPException(status_code=503, detail="order_persist_failed")


@app.get("/v1/orders/{order_id}")
async def get_order(order_id: str):
    if redis_client is not None:
        try:
            cached = await redis_client.get(f"order:{order_id}")
            if cached:
                data = json.loads(cached)
                if data.get("status") != "PENDING":
                    return data
        except Exception as exc:
            logger.warning(f"Best-effort Redis cache read failed: {type(exc).__name__}")
    if db_pool is None:
        await ensure_dependencies()
    if db_pool is None:
        raise HTTPException(status_code=503, detail="db_unavailable")
    async with db_pool.acquire() as conn:
        row = await conn.fetchrow(
            "SELECT id, sku, quantity, customer_name, status, failure_reason, correlation_id FROM orders WHERE id = $1",
            order_id,
        )
    if not row:
        raise HTTPException(status_code=404, detail="order_not_found")
    result = dict(row)
    if redis_client is not None and result.get("status") != "PENDING":
        try:
            await redis_client.set(f"order:{order_id}", json.dumps(result), ex=60)
        except Exception:
            pass
    return result


@app.post("/v1/debug/fail")
async def debug_fail(mode: str = "error"):
    if not ENABLE_DEBUG_ENDPOINTS:
        raise HTTPException(status_code=404, detail="not_found")
    if mode == "timeout":
        await asyncio.sleep(5)
    raise HTTPException(status_code=503, detail="injected_chaos_failure")
