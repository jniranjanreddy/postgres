-- Optional: isolate practice objects in their own schema
CREATE SCHEMA IF NOT EXISTS practice_lab;
SET search_path TO practice_lab, public;

-- Optional extensions for practice (uncomment if superuser/allowed in your environment)
-- CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
-- CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- 1. USERS
CREATE TABLE users (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    email           TEXT NOT NULL UNIQUE,
    full_name       TEXT NOT NULL,
    role            TEXT NOT NULL DEFAULT 'member'
                    CHECK (role IN ('member', 'admin', 'support')),
    preferences     JSONB NOT NULL DEFAULT '{}'::jsonb,
    is_active       BOOLEAN NOT NULL DEFAULT TRUE,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ NULL
);

CREATE INDEX idx_users_preferences_gin ON users USING GIN (preferences jsonb_path_ops);
CREATE INDEX idx_users_active_email ON users (email) WHERE deleted_at IS NULL;

-- 2. ORGANIZATIONS (Multi-tenancy / teams)
CREATE TABLE organizations (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    owner_user_id   BIGINT NOT NULL REFERENCES users (id) ON DELETE RESTRICT,
    name            TEXT NOT NULL,
    slug            TEXT NOT NULL UNIQUE,
    plan_tier       TEXT NOT NULL DEFAULT 'free'
                    CHECK (plan_tier IN ('free', 'pro', 'enterprise')),
    settings        JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_organizations_owner ON organizations (owner_user_id);

-- 3. CATEGORIES (Self-referencing tree for recursive CTEs)
CREATE TABLE categories (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    parent_id       BIGINT NULL REFERENCES categories (id) ON DELETE RESTRICT,
    name            TEXT NOT NULL,
    slug            TEXT NOT NULL UNIQUE,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_categories_parent ON categories (parent_id);

-- 4. PRODUCTS (Catalog, NUMERIC money, JSONB attributes, generated tsvector)
CREATE TABLE products (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    category_id     BIGINT NULL REFERENCES categories (id) ON DELETE SET NULL,
    sku             TEXT NOT NULL UNIQUE,
    title           TEXT NOT NULL,
    description     TEXT NOT NULL DEFAULT '',
    price           NUMERIC(12, 2) NOT NULL CHECK (price >= 0),
    stock_qty       INTEGER NOT NULL DEFAULT 0 CHECK (stock_qty >= 0),
    attributes      JSONB NOT NULL DEFAULT '{}'::jsonb,
    search_vector   TSVECTOR GENERATED ALWAYS AS (
                        setweight(to_tsvector('english', coalesce(title, '')), 'A') ||
                        setweight(to_tsvector('english', coalesce(description, '')), 'B')
                    ) STORED,
    is_published    BOOLEAN NOT NULL DEFAULT TRUE,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_products_category_price ON products (category_id, price);
CREATE INDEX idx_products_attributes_gin ON products USING GIN (attributes);
CREATE INDEX idx_products_search_gin ON products USING GIN (search_vector);

-- 5. ORDERS (Partitioned by month on created_at)
-- Note: In PostgreSQL, partition keys must be part of PRIMARY KEY / UNIQUE constraints.
CREATE TABLE orders (
    id              BIGINT GENERATED ALWAYS AS IDENTITY,
    user_id         BIGINT NOT NULL REFERENCES users (id) ON DELETE RESTRICT,
    organization_id BIGINT NULL REFERENCES organizations (id) ON DELETE SET NULL,
    status          TEXT NOT NULL DEFAULT 'pending'
                    CHECK (status IN ('pending', 'paid', 'fulfilled', 'cancelled', 'refunded')),
    subtotal        NUMERIC(12, 2) NOT NULL CHECK (subtotal >= 0),
    tax_amount      NUMERIC(12, 2) NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
    total_amount    NUMERIC(12, 2) NOT NULL CHECK (total_amount >= 0),
    currency        CHAR(3) NOT NULL DEFAULT 'USD',
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);

-- Sample partitions (add more as you test date ranges)
CREATE TABLE orders_2026_11 PARTITION OF orders
    FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00');

CREATE TABLE orders_2026_12 PARTITION OF orders
    FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');

CREATE TABLE orders_2027_01 PARTITION OF orders
    FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00');

CREATE TABLE orders_default PARTITION OF orders DEFAULT;

CREATE INDEX idx_orders_user_created ON orders (user_id, created_at DESC);
CREATE INDEX idx_orders_status_created ON orders (status, created_at DESC);

-- 6. ORDER_ITEMS (Line items / junction table)
-- Note: Because `orders` is partitioned by (id, created_at), a standard FK to orders(id)
-- requires a UNIQUE constraint on (id) or storing order_created_at if referencing (id, created_at).
-- Below uses a clean surrogate primary key + product FK; add a trigger or composite key if enforcing FK to partitioned orders.
CREATE TABLE order_items (
    id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id            BIGINT NOT NULL,
    order_created_at    TIMESTAMPTZ NOT NULL,
    product_id          BIGINT NOT NULL REFERENCES products (id) ON DELETE RESTRICT,
    quantity            INTEGER NOT NULL CHECK (quantity > 0),
    unit_price          NUMERIC(12, 2) NOT NULL CHECK (unit_price >= 0),
    line_total          NUMERIC(12, 2) GENERATED ALWAYS AS (quantity * unit_price) STORED
);

CREATE INDEX idx_order_items_order ON order_items (order_id);
CREATE INDEX idx_order_items_product ON order_items (product_id);

-- 7. PAYMENTS (Financial attempts, idempotency keys, and transaction practice)
CREATE TABLE payments (
    id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id            BIGINT NOT NULL,
    order_created_at    TIMESTAMPTZ NOT NULL,
    idempotency_key     TEXT NOT NULL UNIQUE,
    provider            TEXT NOT NULL CHECK (provider IN ('stripe', 'adyen', 'paypal', 'manual')),
    amount              NUMERIC(12, 2) NOT NULL CHECK (amount >= 0),
    status              TEXT NOT NULL DEFAULT 'initiated'
                        CHECK (status IN ('initiated', 'succeeded', 'failed', 'refunded')),
    provider_ref        TEXT NULL,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_payments_order ON payments (order_id);

-- 8. EVENTS / AUDIT_LOGS (High-volume append-only table with BRIN + GIN indexes)
CREATE TABLE events (
    id              BIGINT GENERATED ALWAYS AS IDENTITY,
    actor_user_id   BIGINT NULL REFERENCES users (id) ON DELETE SET NULL,
    event_type      TEXT NOT NULL,
    entity_type     TEXT NOT NULL,
    entity_id       TEXT NOT NULL,
    payload         JSONB NOT NULL DEFAULT '{}'::jsonb,
    occurred_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (id, occurred_at)
) PARTITION BY RANGE (occurred_at);

CREATE TABLE events_2026_12 PARTITION OF events
    FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');

CREATE TABLE events_2027_01 PARTITION OF events
    FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00');

CREATE TABLE events_default PARTITION OF events DEFAULT;

-- BRIN is compact and fast for naturally time-ordered append-only data
CREATE INDEX idx_events_occurred_brin ON events USING BRIN (occurred_at);
CREATE INDEX idx_events_payload_gin ON events USING GIN (payload jsonb_path_ops);
CREATE INDEX idx_events_type_time ON events (event_type, occurred_at DESC);

-- 9. SAMPLE VIEW & MATERIALIZED VIEW (For views, refreshes, and reporting queries)
CREATE OR REPLACE VIEW v_active_products AS
SELECT
    p.id,
    p.sku,
    p.title,
    c.name AS category_name,
    p.price,
    p.stock_qty
FROM products p
LEFT JOIN categories c ON c.id = p.category_id
WHERE p.is_published = TRUE;

CREATE MATERIALIZED VIEW mv_daily_order_metrics AS
SELECT
    date_trunc('day', created_at AT TIME ZONE 'UTC') AS day_utc,
    status,
    COUNT(*) AS order_count,
    SUM(total_amount) AS gross_revenue
FROM orders
GROUP BY 1, 2;

CREATE UNIQUE INDEX uq_mv_daily_order_metrics ON mv_daily_order_metrics (day_utc, status);
