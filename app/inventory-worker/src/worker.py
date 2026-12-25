import asyncio
import contextvars
import datetime
import json
import logging
import os
import random
import signal
import sys

import asyncpg
import redis.asyncio as aioredis

SERVICE_NAME = os.getenv("SERVICE_NAME", "inventory-worker")
APP_VERSION = os.getenv("APP_VERSION", "v1.0.0")
DATABASE_URL = os.getenv("DATABASE_URL", "postgresql://orders_app:orders_pass_local@localhost:5432/orders_db")
REDIS_URL = os.getenv("REDIS_URL", "redis://localhost:6379/0")
MAX_ATTEMPTS = int(os.getenv("MAX_EVENT_ATTEMPTS", "3"))

correlation_id_ctx: contextvars.ContextVar[str] = contextvars.ContextVar("correlation_id", default="-")
stop_event: asyncio.Event | None = None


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


def _serialize_dlq_payload(raw_payload, parsed_payload) -> str:
    if isinstance(parsed_payload, dict):
        return json.dumps(parsed_payload)
    if isinstance(raw_payload, dict):
        return json.dumps(raw_payload)
    return json.dumps({"raw": str(raw_payload)})


async def process_once(pool: asyncpg.Pool, rdb: aioredis.Redis | None) -> bool:
    async with pool.acquire() as conn:
        async with conn.transaction():
            ev = await conn.fetchrow(
                """
                SELECT id, payload, attempts
                FROM outbox_events
                WHERE status IN ('NEW', 'RETRY') AND next_retry_at <= NOW()
                ORDER BY created_at ASC
                FOR UPDATE SKIP LOCKED
                LIMIT 1
                """
            )
            if not ev:
                return False

            raw_payload = ev["payload"]
            payload = None
            order_id = None
            corr_token = correlation_id_ctx.set("-")
            try:
                # Savepoint isolates errors so retry / DLQ writes succeed on the outer transaction.
                async with conn.transaction():
                    payload = json.loads(raw_payload) if isinstance(raw_payload, str) else raw_payload
                    if not isinstance(payload, dict):
                        raise ValueError("Outbox payload must be a JSON object")
                    order_id = payload["order_id"]
                    sku = payload["sku"]
                    qty = int(payload["quantity"])
                    if qty <= 0:
                        raise ValueError("Quantity must be positive")
                    correlation_id_ctx.set(str(payload.get("correlation_id") or order_id))

                    updated = await conn.fetchrow(
                        """
                        UPDATE inventory_items
                        SET available_qty = available_qty - $1, updated_at = NOW()
                        WHERE sku = $2 AND available_qty >= $1
                        RETURNING available_qty
                        """,
                        qty, sku,
                    )
                    if updated:
                        await conn.execute(
                            "UPDATE orders SET status = 'CONFIRMED', updated_at = NOW() WHERE id = $1",
                            order_id,
                        )
                        logger.info(f"Order confirmed order_id={order_id} sku={sku} qty={qty}")
                    else:
                        await conn.execute(
                            "UPDATE orders SET status = 'REJECTED', failure_reason = 'OUT_OF_STOCK', updated_at = NOW() WHERE id = $1",
                            order_id,
                        )
                        logger.warning(f"Order rejected (out of stock) order_id={order_id} sku={sku} qty={qty}")

                    await conn.execute(
                        "UPDATE outbox_events SET status = 'COMPLETED', updated_at = NOW() WHERE id = $1",
                        ev["id"],
                    )

                if rdb is not None and order_id:
                    try:
                        await rdb.delete(f"order:{order_id}")
                    except Exception as cache_exc:
                        logger.warning(f"Best-effort cache invalidation failed: {type(cache_exc).__name__}")
                return True
            except Exception as exc:
                attempts = ev["attempts"] + 1
                err_msg = f"{type(exc).__name__}: {exc}"
                logger.error(f"Event processing failed event_id={ev['id']} attempt={attempts}/{MAX_ATTEMPTS}: {err_msg}")
                if attempts >= MAX_ATTEMPTS:
                    dlq_json = _serialize_dlq_payload(raw_payload, payload)
                    await conn.execute(
                        "INSERT INTO dead_letter_events (id, event_id, payload, error_message) "
                        "VALUES (gen_random_uuid()::text, $1, $2::jsonb, $3)",
                        ev["id"], dlq_json, err_msg,
                    )
                    await conn.execute(
                        "UPDATE outbox_events SET status = 'DEAD_LETTER', attempts = $2, last_error = $3, updated_at = NOW() WHERE id = $1",
                        ev["id"], attempts, err_msg,
                    )
                    if order_id:
                        await conn.execute(
                            "UPDATE orders SET status = 'FAILED', failure_reason = 'DLQ_EXHAUSTED', updated_at = NOW() WHERE id = $1",
                            order_id,
                        )
                else:
                    backoff = (2 ** attempts) + random.uniform(0, 1)
                    await conn.execute(
                        "UPDATE outbox_events SET status = 'RETRY', attempts = $2, last_error = $3, "
                        "next_retry_at = NOW() + make_interval(secs => $4), updated_at = NOW() WHERE id = $1",
                        ev["id"], attempts, err_msg, backoff,
                    )
                return True
            finally:
                correlation_id_ctx.reset(corr_token)


async def _connect_with_retry(shutdown_ev: asyncio.Event):
    pool = None
    rdb = None
    attempt = 0
    while not shutdown_ev.is_set():
        attempt += 1
        try:
            if pool is None:
                pool = await asyncpg.create_pool(DATABASE_URL, min_size=1, max_size=5, command_timeout=5.0)
                logger.info("Connected to PostgreSQL pool")
            if rdb is None:
                candidate = aioredis.from_url(REDIS_URL, socket_timeout=2.0, socket_connect_timeout=2.0)
                await candidate.ping()
                rdb = candidate
                logger.info("Connected to Redis")
            return pool, rdb
        except Exception as exc:
            delay = min(15.0, 1.0 * (2 ** min(attempt - 1, 4))) + random.uniform(0, 0.5)
            logger.error(f"Startup dependency connect failed ({type(exc).__name__}); retrying in {delay:.1f}s")
            try:
                await asyncio.wait_for(shutdown_ev.wait(), timeout=delay)
            except TimeoutError:
                pass
    return pool, rdb


async def main():
    global stop_event
    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()

    def _request_stop():
        logger.warning("Shutdown signal received; draining worker loop")
        stop_event.set()

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(sig, _request_stop)
        except NotImplementedError:
            signal.signal(sig, lambda *_: _request_stop())

    pool, rdb = await _connect_with_retry(stop_event)
    if stop_event.is_set():
        if pool is not None:
            await pool.close()
        if rdb is not None:
            await rdb.aclose()
        logger.info("inventory-worker exited before processing")
        return

    logger.info(f"{SERVICE_NAME} started version={APP_VERSION}")
    try:
        while not stop_event.is_set():
            try:
                processed = await process_once(pool, rdb)
                if not processed:
                    try:
                        await asyncio.wait_for(stop_event.wait(), timeout=1.0)
                    except TimeoutError:
                        pass
            except Exception as exc:
                logger.error(f"Worker loop error: {type(exc).__name__}: {exc}")
                try:
                    await asyncio.wait_for(stop_event.wait(), timeout=2.0)
                except TimeoutError:
                    pass
    finally:
        if pool is not None:
            await pool.close()
        if rdb is not None:
            await rdb.aclose()
        logger.info("inventory-worker exited cleanly")


if __name__ == "__main__":
    asyncio.run(main())
