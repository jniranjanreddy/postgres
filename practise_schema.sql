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


BEGIN;

SET search_path TO practice_lab, public;

-- Clear existing rows cleanly if re-running
TRUNCATE TABLE
    events,
    payments,
    order_items,
    orders,
    products,
    categories,
    organizations,
    users
RESTART IDENTITY CASCADE;

-- 1. Users (50 rows)
INSERT INTO users (email, full_name, role, preferences, is_active, created_at)
SELECT
    'user' || g || '@example.com',
    'User ' || g,
    CASE
        WHEN g = 1 THEN 'admin'
        WHEN g <= 4 THEN 'support'
        ELSE 'member'
    END,
    jsonb_build_object(
        'theme', CASE WHEN g % 2 = 0 THEN 'dark' ELSE 'light' END,
        'marketing_opt_in', (g % 3 = 0),
        'locale', CASE WHEN g % 5 = 0 THEN 'en-GB' ELSE 'en-US' END
    ),
    (g % 15 <> 0),
    NOW() - ((50 - g) || ' days')::interval
FROM generate_series(1, 50) AS g;

-- 2. Organizations (10 rows)
INSERT INTO organizations (owner_user_id, name, slug, plan_tier, settings)
SELECT
    ((g - 1) % 10) + 1,
    'Workspace ' || g,
    'workspace-' || g,
    CASE
        WHEN g <= 5 THEN 'free'
        WHEN g <= 8 THEN 'pro'
        ELSE 'enterprise'
    END,
    jsonb_build_object('sso_enabled', (g > 8), 'seats_limit', g * 10)
FROM generate_series(1, 10) AS g;

-- 3. Categories (6 rows, hierarchical)
INSERT INTO categories (id, parent_id, name, slug) OVERRIDING SYSTEM VALUE VALUES
    (1, NULL, 'Electronics', 'electronics'),
    (2, 1, 'Computers & Laptops', 'computers-laptops'),
    (3, 1, 'Audio & Headphones', 'audio-headphones'),
    (4, 2, 'Mechanical Keyboards', 'mechanical-keyboards'),
    (5, NULL, 'Home & Office', 'home-office'),
    (6, 5, 'Desk Accessories', 'desk-accessories');

SELECT setval(
    pg_get_serial_sequence('practice_lab.categories', 'id'),
    COALESCE((SELECT MAX(id) FROM categories), 1)
);

-- 4. Products (100 rows)
INSERT INTO products (category_id, sku, title, description, price, stock_qty, attributes, is_published)
SELECT
    ((g - 1) % 6) + 1,
    'SKU-' || lpad(g::text, 4, '0'),
    'Product Item ' || g || ' ' || (ARRAY['Pro', 'Lite', 'Wireless', 'Ergonomic', 'Studio'])[((g - 1) % 5) + 1],
    'Sample catalog item #' || g || ' designed for PostgreSQL query and full-text search practice.',
    round((15 + ((g * 13.75) % 450))::numeric, 2),
    (g * 7) % 120,
    jsonb_build_object(
        'color', (ARRAY['black', 'silver', 'white', 'navy'])[((g - 1) % 4) + 1],
        'weight_grams', 120 + ((g * 37) % 1800),
        'tags', ARRAY['featured', 'new']
    ),
    (g % 12 <> 0)
FROM generate_series(1, 100) AS g;

-- 5. Orders (20,000 rows across Nov 2026 - Jan 2027)
INSERT INTO orders (user_id, organization_id, status, subtotal, tax_amount, total_amount, currency, created_at)
SELECT
    ((g - 1) % 50) + 1,
    CASE WHEN g % 3 = 0 THEN ((g - 1) % 10) + 1 ELSE NULL END,
    (ARRAY['pending', 'paid', 'fulfilled', 'cancelled', 'refunded'])[((g - 1) % 5) + 1],
    sub,
    tax,
    sub + tax,
    'USD',
    TIMESTAMPTZ '2026-11-01 00:00:00+00' + ((g::numeric / 20000) * INTERVAL '89 days')
FROM (
    SELECT
        g,
        round((20 + ((g * 29.40) % 800))::numeric, 2) AS sub,
        round(((20 + ((g * 29.40) % 800)) * 0.08)::numeric, 2) AS tax
    FROM generate_series(1, 20000) AS g
) s;

-- 6. Order Items (40,000 rows linked to orders and products)
INSERT INTO order_items (order_id, order_created_at, product_id, quantity, unit_price)
SELECT
    o.id,
    o.created_at,
    p.id,
    ((o.id + item_no) % 3) + 1 AS quantity,
    p.price AS unit_price
FROM orders o
CROSS JOIN generate_series(1, 2) AS item_no
JOIN products p ON p.id = (((o.id * 7 + item_no * 13) - 1) % 100) + 1;

-- 7. Payments (15,000 rows)
INSERT INTO payments (order_id, order_created_at, idempotency_key, provider, amount, status, provider_ref, created_at)
SELECT
    o.id,
    o.created_at,
    'idem_order_' || o.id,
    (ARRAY['stripe', 'adyen', 'paypal', 'manual'])[((o.id - 1) % 4) + 1],
    o.total_amount,
    CASE
        WHEN o.status IN ('paid', 'fulfilled') THEN 'succeeded'
        WHEN o.status = 'refunded' THEN 'refunded'
        WHEN o.status = 'cancelled' THEN 'failed'
        ELSE 'initiated'
    END,
    'ref_' || o.id,
    o.created_at + INTERVAL '2 minutes'
FROM orders o
WHERE o.id <= 15000;

-- 8. Events (50,000 rows across Dec 2026 - Jan 2027)
INSERT INTO events (actor_user_id, event_type, entity_type, entity_id, payload, occurred_at)
SELECT
    ((g - 1) % 50) + 1,
    (ARRAY['order.created', 'order.paid', 'product.viewed', 'user.login', 'export.requested'])[((g - 1) % 5) + 1],
    (ARRAY['order', 'product', 'user', 'organization'])[((g - 1) % 4) + 1],
    ((g % 10000) + 1)::text,
    jsonb_build_object(
        'ip', '192.0.2.' || ((g % 250) + 1),
        'retry_count', g % 4,
        'source', (ARRAY['web', 'mobile', 'api'])[((g - 1) % 3) + 1]
    ),
    TIMESTAMPTZ '2026-12-01 00:00:00+00' + ((g::numeric / 50000) * INTERVAL '59 days')
FROM generate_series(1, 50000) AS g;

REFRESH MATERIALIZED VIEW mv_daily_order_metrics;

ANALYZE;

COMMIT;

-- Verify row counts immediately
SET search_path TO practice_lab, public;

SELECT table_name, (xpath('/row/cnt/text()', query_to_xml(
    format('SELECT count(*) AS cnt FROM %I.%I', table_schema, table_name), false, true, ''
)))[1]::text::bigint AS row_count
FROM information_schema.tables
WHERE table_schema = 'practice_lab'
ORDER BY table_name;
