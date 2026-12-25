# Runbook 04: DB Migrations, Transactional Outbox & Dead-Letter Queue (DLQ)

## Symptoms
- Orders remain stuck in `PENDING` instead of transitioning to `CONFIRMED` or `REJECTED`.
- `orders-api` returns `503 order_persist_failed` or `500` after a release.
- Rows appear in `dead_letter_events`, or `outbox_events` shows `status = 'RETRY'` / `'DEAD_LETTER'`.

## Impact
- Inventory stock is not deducted and customers see unconfirmed orders.

## Diagnosis
1. **Check migration state:**
   ```sql
   SELECT version, applied_at FROM schema_migrations ORDER BY applied_at;
   ```
2. **Inspect stuck outbox & DLQ events:**
   ```sql
   SELECT status, COUNT(*) FROM outbox_events GROUP BY status;
   SELECT id, attempts, last_error, next_retry_at FROM outbox_events
   WHERE status IN ('NEW', 'RETRY', 'DEAD_LETTER') ORDER BY created_at ASC LIMIT 20;
   SELECT event_id, error_message, payload, created_at FROM dead_letter_events
   ORDER BY created_at DESC LIMIT 20;
   ```
3. **Trace by `correlation_id`:** find the `X-Request-ID` / `correlation_id` from the API response and grep both `orders-api` and `inventory-worker` JSON logs for that ID.
4. **Verify worker savepoint isolation:** a single poison payload should transition to `RETRY` -> `DEAD_LETTER` after `MAX_EVENT_ATTEMPTS` (default `3`) **without** blocking valid events behind it.

## Resolution
- **If schema is behind:** run `./scripts/migrate.sh` (local) or check `kubectl logs job/db-migrate -n platform-<env>` (Kubernetes).
- **If a transient dependency error filled `RETRY`:** once DB/Redis recovers, events auto-retry after `next_retry_at` backoff expires.
- **To replay a resolved DLQ event safely:**
  ```sql
  UPDATE outbox_events
  SET status = 'RETRY', attempts = 0, next_retry_at = NOW(), last_error = NULL
  WHERE id = '<event_id>';
  ```
- **Schema change safety:** always follow **expand-and-contract** (`002_expand_orders_audit.sql`) — add nullable columns first, deploy new code, backfill if needed, and only drop old columns in a later release so rollbacks always stay compatible.

## Verification & Prevention
- Verify `SELECT status, COUNT(*) FROM outbox_events GROUP BY status;` drains to `COMPLETED`.
- Run `./scripts/smoke-test.sh` to confirm end-to-end `POST /v1/orders` -> `CONFIRMED` order processing.
