-- ============================================================================
-- DairyFlow — Layerbase PostgreSQL Schema
-- Compatible with PostgreSQL 14+ / 15 / 16 (Standard SQL, JSONB, BigInt epoch ms)
-- Paste this entire file into your Layerbase PostgreSQL SQL editor to initialize.
-- ============================================================================

CREATE TABLE IF NOT EXISTS dairies (
    id                TEXT PRIMARY KEY,
    business_name     TEXT NOT NULL,
    owner_name        TEXT NOT NULL,
    mobile_number     TEXT NOT NULL,
    email             TEXT,
    address           TEXT NOT NULL,
    city              TEXT NOT NULL,
    state             TEXT NOT NULL,
    pin_code          TEXT NOT NULL,
    logo_uri          TEXT,
    created_at        BIGINT NOT NULL,
    updated_at        BIGINT NOT NULL,
    server_synced_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_dairies_mobile ON dairies (mobile_number);

-- ----------------------------------------------------------------------------
-- Cloud Owner Accounts (Server-side scrypt password hashes for per-dairy JWT)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS cloud_accounts (
    id                TEXT PRIMARY KEY,
    dairy_id          TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    mobile_number     TEXT NOT NULL UNIQUE,
    password_hash     TEXT NOT NULL,
    owner_name        TEXT NOT NULL,
    role              TEXT NOT NULL DEFAULT 'OWNER' CHECK (role IN ('OWNER', 'ADMIN')),
    created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_cloud_accounts_dairy ON cloud_accounts (dairy_id);

-- ----------------------------------------------------------------------------
-- Staff (No password/PIN hashes are synced from the Android client)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS staff (
    id                TEXT PRIMARY KEY,
    dairy_id          TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    full_name         TEXT NOT NULL,
    mobile_number     TEXT NOT NULL,
    login_id          TEXT NOT NULL,
    designation       TEXT NOT NULL,
    responsibilities  TEXT NOT NULL DEFAULT '',
    is_active         BOOLEAN NOT NULL DEFAULT TRUE,
    permissions       JSONB NOT NULL DEFAULT '{}'::jsonb,
    is_deleted        BOOLEAN NOT NULL DEFAULT FALSE,
    created_at        BIGINT NOT NULL,
    updated_at        BIGINT NOT NULL,
    server_synced_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, login_id)
);

CREATE INDEX IF NOT EXISTS idx_staff_dairy ON staff (dairy_id);

-- ----------------------------------------------------------------------------
-- Categories (Product & Expense categories)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS categories (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    name                TEXT NOT NULL,
    is_expense_category BOOLEAN NOT NULL DEFAULT FALSE,
    is_deleted          BOOLEAN NOT NULL DEFAULT FALSE,
    created_at          BIGINT NOT NULL,
    updated_at          BIGINT NOT NULL,
    server_synced_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_categories_dairy ON categories (dairy_id);

-- ----------------------------------------------------------------------------
-- Raw Materials Catalog
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS raw_materials (
    id                TEXT PRIMARY KEY,
    dairy_id          TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    material_code     TEXT NOT NULL,
    name              TEXT NOT NULL,
    category          TEXT NOT NULL,
    unit              TEXT NOT NULL,
    cost_per_unit     DOUBLE PRECISION NOT NULL DEFAULT 0,
    current_stock     DOUBLE PRECISION NOT NULL DEFAULT 0,
    minimum_stock     DOUBLE PRECISION NOT NULL DEFAULT 0,
    supplier_name     TEXT,
    notes             TEXT NOT NULL DEFAULT '',
    is_active         BOOLEAN NOT NULL DEFAULT TRUE,
    is_deleted        BOOLEAN NOT NULL DEFAULT FALSE,
    created_at        BIGINT NOT NULL,
    updated_at        BIGINT NOT NULL,
    server_synced_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_raw_materials_dairy ON raw_materials (dairy_id);
CREATE INDEX IF NOT EXISTS idx_raw_materials_code ON raw_materials (dairy_id, material_code);

-- ----------------------------------------------------------------------------
-- Raw Material Stock Movements
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS raw_material_movements (
    id                         TEXT PRIMARY KEY,
    dairy_id                   TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    raw_material_id            TEXT NOT NULL,
    raw_material_name_snapshot TEXT NOT NULL,
    movement_type              TEXT NOT NULL CHECK (
        movement_type IN ('OPENING', 'RECEIPT', 'PRODUCTION_USE', 'ADJUSTMENT_IN', 'ADJUSTMENT_OUT')
    ),
    quantity_delta             DOUBLE PRECISION NOT NULL,
    stock_after                DOUBLE PRECISION NOT NULL,
    unit_cost                  DOUBLE PRECISION NOT NULL DEFAULT 0,
    reference_id               TEXT,
    reason                     TEXT NOT NULL DEFAULT '',
    movement_date              BIGINT NOT NULL,
    created_by_user_id         TEXT,
    created_by_name            TEXT,
    created_at                 BIGINT NOT NULL,
    updated_at                 BIGINT NOT NULL,
    server_synced_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_rm_movements_dairy ON raw_material_movements (dairy_id);
CREATE INDEX IF NOT EXISTS idx_rm_movements_material ON raw_material_movements (raw_material_id);

-- ----------------------------------------------------------------------------
-- Finished Products
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS products (
    id                TEXT PRIMARY KEY,
    dairy_id          TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    product_code      TEXT NOT NULL,
    name              TEXT NOT NULL,
    description       TEXT NOT NULL DEFAULT '',
    category          TEXT NOT NULL,
    unit              TEXT NOT NULL,
    purchase_price    DOUBLE PRECISION NOT NULL DEFAULT 0,
    selling_price     DOUBLE PRECISION NOT NULL DEFAULT 0,
    current_stock     DOUBLE PRECISION NOT NULL DEFAULT 0,
    minimum_stock     DOUBLE PRECISION NOT NULL DEFAULT 0,
    is_active         BOOLEAN NOT NULL DEFAULT TRUE,
    is_deleted        BOOLEAN NOT NULL DEFAULT FALSE,
    created_at        BIGINT NOT NULL,
    updated_at        BIGINT NOT NULL,
    server_synced_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_products_dairy ON products (dairy_id);
CREATE INDEX IF NOT EXISTS idx_products_code ON products (dairy_id, product_code);

-- ----------------------------------------------------------------------------
-- Purchases
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS purchases (
    id                     TEXT PRIMARY KEY,
    dairy_id               TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    purchase_number        TEXT NOT NULL,
    supplier_name          TEXT NOT NULL,
    product_id             TEXT NOT NULL,
    product_name_snapshot  TEXT NOT NULL,
    unit_snapshot          TEXT NOT NULL,
    quantity               DOUBLE PRECISION NOT NULL,
    returned_quantity      DOUBLE PRECISION NOT NULL DEFAULT 0,
    unit_purchase_price    DOUBLE PRECISION NOT NULL,
    additional_charges     DOUBLE PRECISION NOT NULL DEFAULT 0,
    total_amount           DOUBLE PRECISION NOT NULL,
    purchase_date          BIGINT NOT NULL,
    payment_status         TEXT NOT NULL CHECK (payment_status IN ('PAID', 'PARTIAL', 'UNPAID')),
    paid_amount            DOUBLE PRECISION NOT NULL DEFAULT 0,
    notes                  TEXT NOT NULL DEFAULT '',
    is_reversed            BOOLEAN NOT NULL DEFAULT FALSE,
    is_deleted             BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id     TEXT,
    created_by_name        TEXT,
    created_at             BIGINT NOT NULL,
    updated_at             BIGINT NOT NULL,
    server_synced_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_purchases_dairy ON purchases (dairy_id);
CREATE INDEX IF NOT EXISTS idx_purchases_product ON purchases (product_id);
CREATE INDEX IF NOT EXISTS idx_purchases_date ON purchases (dairy_id, purchase_date DESC);

-- ----------------------------------------------------------------------------
-- Sales
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS sales (
    id                     TEXT PRIMARY KEY,
    dairy_id               TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    sale_number            TEXT NOT NULL,
    product_id             TEXT NOT NULL,
    product_name_snapshot  TEXT NOT NULL,
    unit_snapshot          TEXT NOT NULL,
    quantity               DOUBLE PRECISION NOT NULL,
    returned_quantity      DOUBLE PRECISION NOT NULL DEFAULT 0,
    unit_selling_price     DOUBLE PRECISION NOT NULL,
    unit_cost_snapshot     DOUBLE PRECISION NOT NULL DEFAULT 0,
    total_amount           DOUBLE PRECISION NOT NULL,
    customer_name          TEXT,
    payment_method         TEXT NOT NULL CHECK (payment_method IN ('CASH', 'UPI', 'BANK_TRANSFER', 'CREDIT', 'CARD')),
    payment_status         TEXT NOT NULL CHECK (payment_status IN ('PAID', 'PARTIAL', 'UNPAID')),
    paid_amount            DOUBLE PRECISION NOT NULL DEFAULT 0,
    sale_date              BIGINT NOT NULL,
    notes                  TEXT NOT NULL DEFAULT '',
    is_reversed            BOOLEAN NOT NULL DEFAULT FALSE,
    is_deleted             BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id     TEXT,
    created_by_name        TEXT,
    created_at             BIGINT NOT NULL,
    updated_at             BIGINT NOT NULL,
    server_synced_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_sales_dairy ON sales (dairy_id);
CREATE INDEX IF NOT EXISTS idx_sales_product ON sales (product_id);
CREATE INDEX IF NOT EXISTS idx_sales_date ON sales (dairy_id, sale_date DESC);

-- ----------------------------------------------------------------------------
-- Production Batches
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS productions (
    id                             TEXT PRIMARY KEY,
    dairy_id                       TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    batch_number                   TEXT NOT NULL,
    finished_product_id            TEXT NOT NULL,
    finished_product_name_snapshot TEXT NOT NULL,
    unit_snapshot                  TEXT NOT NULL,
    quantity_produced              DOUBLE PRECISION NOT NULL,
    raw_materials                  JSONB NOT NULL DEFAULT '[]'::jsonb,
    additional_manufacturing_exp   DOUBLE PRECISION NOT NULL DEFAULT 0,
    total_production_cost          DOUBLE PRECISION NOT NULL,
    cost_per_unit                  DOUBLE PRECISION NOT NULL,
    production_date                BIGINT NOT NULL,
    notes                          TEXT NOT NULL DEFAULT '',
    is_deleted                     BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id             TEXT,
    created_by_name                TEXT,
    created_at                     BIGINT NOT NULL,
    updated_at                     BIGINT NOT NULL,
    server_synced_at               TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_productions_dairy ON productions (dairy_id);
CREATE INDEX IF NOT EXISTS idx_productions_finished ON productions (finished_product_id);

-- ----------------------------------------------------------------------------
-- Sales Returns
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS sales_returns (
    id                     TEXT PRIMARY KEY,
    dairy_id               TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    return_number          TEXT NOT NULL,
    sale_id                TEXT NOT NULL,
    sale_number_snapshot   TEXT,
    product_id             TEXT NOT NULL,
    product_name_snapshot  TEXT,
    return_quantity        DOUBLE PRECISION NOT NULL,
    unit_price_snapshot    DOUBLE PRECISION,
    unit_cost_snapshot     DOUBLE PRECISION,
    refund_amount          DOUBLE PRECISION NOT NULL,
    reason                 TEXT NOT NULL DEFAULT '',
    is_resalable           BOOLEAN NOT NULL DEFAULT FALSE,
    refund_method          TEXT NOT NULL,
    return_date            BIGINT NOT NULL,
    is_deleted             BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id     TEXT,
    created_by_name        TEXT,
    created_at             BIGINT NOT NULL,
    updated_at             BIGINT NOT NULL,
    server_synced_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_sales_returns_dairy ON sales_returns (dairy_id);
CREATE INDEX IF NOT EXISTS idx_sales_returns_sale ON sales_returns (sale_id);

-- ----------------------------------------------------------------------------
-- Purchase Returns
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS purchase_returns (
    id                       TEXT PRIMARY KEY,
    dairy_id                 TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    return_number            TEXT NOT NULL,
    purchase_id              TEXT NOT NULL,
    purchase_number_snapshot TEXT,
    product_id               TEXT NOT NULL,
    product_name_snapshot    TEXT,
    return_quantity          DOUBLE PRECISION NOT NULL,
    unit_cost_snapshot       DOUBLE PRECISION,
    credit_amount            DOUBLE PRECISION NOT NULL,
    reason                   TEXT NOT NULL DEFAULT '',
    settlement_type          TEXT NOT NULL DEFAULT '',
    return_date              BIGINT NOT NULL,
    is_deleted               BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id       TEXT,
    created_by_name          TEXT,
    created_at               BIGINT NOT NULL,
    updated_at               BIGINT NOT NULL,
    server_synced_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_purchase_returns_dairy ON purchase_returns (dairy_id);
CREATE INDEX IF NOT EXISTS idx_purchase_returns_purchase ON purchase_returns (purchase_id);

-- ----------------------------------------------------------------------------
-- Expenses
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS expenses (
    id                    TEXT PRIMARY KEY,
    dairy_id              TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    title                 TEXT NOT NULL,
    category              TEXT NOT NULL,
    scope                 TEXT NOT NULL CHECK (scope IN ('PRODUCT_SPECIFIC', 'OVERALL_BUSINESS')),
    product_id            TEXT,
    product_name_snapshot TEXT,
    allocation_method     TEXT NOT NULL,
    amount                DOUBLE PRECISION NOT NULL,
    expense_date          BIGINT NOT NULL,
    notes                 TEXT NOT NULL DEFAULT '',
    is_deleted            BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id    TEXT,
    created_by_name       TEXT,
    created_at            BIGINT NOT NULL,
    updated_at            BIGINT NOT NULL,
    server_synced_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_expenses_dairy ON expenses (dairy_id);
CREATE INDEX IF NOT EXISTS idx_expenses_date ON expenses (dairy_id, expense_date DESC);

-- ----------------------------------------------------------------------------
-- Finished Product Stock Movements
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS stock_movements (
    id                    TEXT PRIMARY KEY,
    dairy_id              TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    product_id            TEXT NOT NULL,
    product_name_snapshot TEXT,
    movement_type         TEXT NOT NULL,
    quantity_delta        DOUBLE PRECISION NOT NULL,
    stock_after           DOUBLE PRECISION NOT NULL,
    unit_cost             DOUBLE PRECISION NOT NULL DEFAULT 0,
    reference_id          TEXT,
    reference_number      TEXT,
    reason                TEXT NOT NULL DEFAULT '',
    movement_date         BIGINT NOT NULL,
    created_by_user_id    TEXT,
    created_by_name       TEXT,
    created_at            BIGINT NOT NULL,
    updated_at            BIGINT NOT NULL,
    server_synced_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_stock_movements_dairy ON stock_movements (dairy_id);
CREATE INDEX IF NOT EXISTS idx_stock_movements_product ON stock_movements (product_id);

-- ----------------------------------------------------------------------------
-- Staff & Owner Activity Audit Logs
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS activity_logs (
    id                TEXT PRIMARY KEY,
    dairy_id          TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    actor_id          TEXT NOT NULL,
    actor_name        TEXT NOT NULL,
    actor_role        TEXT NOT NULL,
    module            TEXT NOT NULL,
    action            TEXT NOT NULL,
    summary           TEXT NOT NULL,
    event_timestamp   BIGINT NOT NULL,
    server_synced_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_activity_logs_dairy ON activity_logs (dairy_id, event_timestamp DESC);

-- ----------------------------------------------------------------------------
-- Deleted Records Tombstones (For multi-device deletion sync)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS deleted_records (
    id                 TEXT PRIMARY KEY,
    dairy_id           TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    entity_type        TEXT NOT NULL,
    record_id          TEXT NOT NULL,
    deleted_at         BIGINT NOT NULL,
    deleted_by_user_id TEXT NOT NULL,
    server_synced_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_deleted_records_dairy ON deleted_records (dairy_id);
CREATE INDEX IF NOT EXISTS idx_deleted_records_target ON deleted_records (dairy_id, entity_type, record_id);

-- ----------------------------------------------------------------------------
-- Sync Batch Audit Log (Tracks every manual or scheduled push from Android)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS sync_batches (
    sync_batch_id     TEXT PRIMARY KEY,
    dairy_id          TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    trigger_type      TEXT NOT NULL CHECK (trigger_type IN ('MANUAL', 'SCHEDULED')),
    record_count      INTEGER NOT NULL DEFAULT 0,
    app_version       TEXT,
    client_timestamp  BIGINT NOT NULL,
    received_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_sync_batches_dairy ON sync_batches (dairy_id, received_at DESC);
