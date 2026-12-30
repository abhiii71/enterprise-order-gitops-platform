# Live v2 Feature Demo (Customer Email via GitOps)

Right now this entire repository is at a clean **`v1.0.0`** baseline:
- `app/orders-web/index.html` collects **SKU**, **Quantity**, and **Customer Name** only.
- `app/orders-api/src/main.py` accepts `customer_name` (no `customer_email` yet).
- `db/migrations/` has `001_initial_schema.sql` and `002_expand_orders_audit.sql`.

When you want to demonstrate a real **`v1` -> `v2` GitOps rollout and rollback** in an interview, make the `v2` change manually on a feature branch:

## Step 1: Create a Feature Branch
```bash
git checkout -b feat/v2-customer-email
```

## Step 2: Add the Expand-and-Contract Migration
Create `db/migrations/003_expand_orders_customer_email.sql`:
```sql
ALTER TABLE orders
    ADD COLUMN IF NOT EXISTS customer_email VARCHAR(256) NULL;
```
> **Kubernetes note:** `deploy/kustomize/base/db-migrations-configmap.yaml` holds a copy of the SQL files for the `Sync` wave `1` `db-migrate` Job — add `003_expand_orders_customer_email.sql` there too before deploying to Kind/EKS.

## Step 3: Update `orders-api` and `orders-web`
1. In `app/orders-api/src/main.py`, add `customer_email: str | None = Field(default=None, max_length=256)` to `OrderRequest`, include `customer_email` in `INSERT INTO orders` and `SELECT ... FROM orders`, and return it in the response JSON.
2. In `app/orders-web/index.html`, add the email input field inside `#orderForm` and include `customer_email` in the `POST /v1/orders` payload.

## Step 4: Commit, Tag `v2.0.0`, and Deploy Live
```bash
git add db/migrations/003_expand_orders_customer_email.sql app/orders-api/src/main.py app/orders-web/index.html
git commit -m "feat(v2): add optional customer_email across db, api, and web UI"
git checkout main
git merge --no-ff feat/v2-customer-email -m "Merge feat/v2-customer-email"
git tag -a v2.0.0 -m "Release v2.0.0: customer_email support"

# Local live upgrade
APP_VERSION=v2.0.0 docker compose up -d --build orders-api
./scripts/migrate.sh
```
Refresh `http://127.0.0.1:3001` — the badge flips to **`v2.0.0`** and the Email input appears.

## Step 5: Prove Safe Rollback to `v1.0.0`
```bash
APP_VERSION=v1.0.0 docker compose up -d --no-deps orders-api
```
Because `customer_email` is nullable (expand-and-contract), **`v1.0.0` continues serving orders cleanly** against the `v2` database schema.
