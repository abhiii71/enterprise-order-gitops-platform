-- Expand-and-contract example: add nullable column first so old and new
-- app versions coexist safely during rolling upgrades and rollbacks.
ALTER TABLE orders
    ADD COLUMN IF NOT EXISTS correlation_id VARCHAR(128);

CREATE INDEX IF NOT EXISTS idx_orders_correlation_id
    ON orders (correlation_id)
    WHERE correlation_id IS NOT NULL;
