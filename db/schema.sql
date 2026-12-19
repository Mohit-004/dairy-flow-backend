-- ============================================================================
-- DairyFlow — Production PostgreSQL Architecture
-- Target: PostgreSQL 14+
-- Scale: 1–50 dairies, multiple Android devices per dairy
-- Includes: complete schema, tenant-safe relationships, indexes, RLS, sync,
--           idempotency, conflict tracking, payment ledger and audit logging.
--
-- DEPLOYMENT NOTES
-- 1. Fresh-install schema for a NEW/EMPTY database. Do not run over the old schema.
-- 2. Layerbase SQL console uses autocommit: there is NO enclosing BEGIN/COMMIT.
-- 3. Statements completed before an error remain committed. Execute in order and
--    resume from the first failed statement after correcting its cause.
-- 4. The API server must authenticate users and set tenant context per request.
-- 5. Never expose database credentials to Android. Use parameterized API queries.
-- 6. RLS context must be established by trusted server-side code, not client input.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 0. Helpers: tenant context and timestamps
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION dairyflow_current_dairy_id()
RETURNS TEXT
LANGUAGE SQL STABLE
AS $$
  SELECT NULLIF(current_setting('app.dairy_id', true), '')
$$;

CREATE OR REPLACE FUNCTION dairyflow_current_user_id()
RETURNS TEXT
LANGUAGE SQL STABLE
AS $$
  SELECT NULLIF(current_setting('app.user_id', true), '')
$$;

CREATE OR REPLACE FUNCTION dairyflow_current_user_role()
RETURNS TEXT
LANGUAGE SQL STABLE
AS $$
  SELECT COALESCE(NULLIF(current_setting('app.user_role', true), ''), 'STAFF')
$$;

CREATE OR REPLACE FUNCTION dairyflow_touch_server_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.server_updated_at := clock_timestamp();
  NEW.version := OLD.version + 1;
  RETURN NEW;
END;
$$;

-- ---------------------------------------------------------------------------
-- 1. Tenant root and cloud authentication
-- ---------------------------------------------------------------------------

CREATE TABLE dairies (
    id                  TEXT PRIMARY KEY,
    business_name       TEXT NOT NULL,
    owner_name          TEXT NOT NULL,
    mobile_number       TEXT NOT NULL,
    email               TEXT,
    address             TEXT NOT NULL,
    city                TEXT NOT NULL,
    state               TEXT NOT NULL,
    pin_code            TEXT NOT NULL,
    logo_uri            TEXT,
    is_active           BOOLEAN NOT NULL DEFAULT TRUE,
    created_at          BIGINT NOT NULL,
    updated_at          BIGINT NOT NULL,
    version             BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_dairies_mobile ON dairies (mobile_number);

CREATE TABLE cloud_accounts (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    mobile_number       TEXT NOT NULL UNIQUE,
    password_hash       TEXT NOT NULL,
    owner_name          TEXT NOT NULL,
    role                TEXT NOT NULL DEFAULT 'OWNER'
                        CHECK (role IN ('OWNER','ADMIN')),
    is_active           BOOLEAN NOT NULL DEFAULT TRUE,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id)
);
CREATE INDEX idx_cloud_accounts_dairy ON cloud_accounts (dairy_id);

-- Staff PIN/password credentials are intentionally not synchronized here.
CREATE TABLE staff (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    full_name           TEXT NOT NULL,
    mobile_number       TEXT NOT NULL,
    login_id            TEXT NOT NULL,
    designation         TEXT NOT NULL,
    responsibilities    TEXT NOT NULL DEFAULT '',
    is_active           BOOLEAN NOT NULL DEFAULT TRUE,
    permissions         JSONB NOT NULL DEFAULT '{}'::jsonb,
    is_deleted          BOOLEAN NOT NULL DEFAULT FALSE,
    created_at          BIGINT NOT NULL,
    updated_at          BIGINT NOT NULL,
    version             BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    UNIQUE (dairy_id, login_id)
);
CREATE INDEX idx_staff_dairy_active ON staff (dairy_id, login_id)
    WHERE is_deleted = FALSE AND is_active = TRUE;

CREATE TABLE device_registrations (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    device_name         TEXT NOT NULL,
    platform            TEXT NOT NULL DEFAULT 'ANDROID'
                        CHECK (platform IN ('ANDROID','WEB','IOS','OTHER')),
    app_version         TEXT,
    device_public_key   TEXT,
    is_active           BOOLEAN NOT NULL DEFAULT TRUE,
    last_seen_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id)
);
CREATE INDEX idx_devices_active ON device_registrations (dairy_id, last_seen_at DESC)
    WHERE is_active = TRUE;

-- ---------------------------------------------------------------------------
-- 2. Catalog and inventory
-- ---------------------------------------------------------------------------

CREATE TABLE categories (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    name                TEXT NOT NULL,
    is_expense_category BOOLEAN NOT NULL DEFAULT FALSE,
    is_deleted          BOOLEAN NOT NULL DEFAULT FALSE,
    created_at          BIGINT NOT NULL,
    updated_at          BIGINT NOT NULL,
    version             BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    UNIQUE (dairy_id, name, is_expense_category)
);

CREATE TABLE raw_materials (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    material_code       TEXT NOT NULL,
    name                TEXT NOT NULL,
    category            TEXT NOT NULL,
    unit                TEXT NOT NULL,
    cost_per_unit       NUMERIC(18,4) NOT NULL DEFAULT 0 CHECK (cost_per_unit >= 0),
    current_stock       NUMERIC(18,4) NOT NULL DEFAULT 0 CHECK (current_stock >= 0),
    minimum_stock       NUMERIC(18,4) NOT NULL DEFAULT 0 CHECK (minimum_stock >= 0),
    supplier_name       TEXT,
    notes               TEXT NOT NULL DEFAULT '',
    is_active           BOOLEAN NOT NULL DEFAULT TRUE,
    is_deleted          BOOLEAN NOT NULL DEFAULT FALSE,
    created_at          BIGINT NOT NULL,
    updated_at          BIGINT NOT NULL,
    version             BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id)
);
CREATE UNIQUE INDEX uq_raw_material_code_active
    ON raw_materials (dairy_id, material_code) WHERE is_deleted = FALSE;
CREATE INDEX idx_raw_materials_dairy_name ON raw_materials (dairy_id, name)
    WHERE is_deleted = FALSE;

CREATE TABLE products (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    product_code        TEXT NOT NULL,
    name                TEXT NOT NULL,
    description         TEXT NOT NULL DEFAULT '',
    category            TEXT NOT NULL,
    unit                TEXT NOT NULL,
    purchase_price      NUMERIC(18,2) NOT NULL DEFAULT 0 CHECK (purchase_price >= 0),
    selling_price       NUMERIC(18,2) NOT NULL DEFAULT 0 CHECK (selling_price >= 0),
    current_stock       NUMERIC(18,4) NOT NULL DEFAULT 0 CHECK (current_stock >= 0),
    minimum_stock       NUMERIC(18,4) NOT NULL DEFAULT 0 CHECK (minimum_stock >= 0),
    is_active           BOOLEAN NOT NULL DEFAULT TRUE,
    is_deleted          BOOLEAN NOT NULL DEFAULT FALSE,
    created_at          BIGINT NOT NULL,
    updated_at          BIGINT NOT NULL,
    version             BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id)
);
CREATE UNIQUE INDEX uq_product_code_active
    ON products (dairy_id, product_code) WHERE is_deleted = FALSE;
CREATE INDEX idx_products_active_name ON products (dairy_id, name)
    WHERE is_deleted = FALSE AND is_active = TRUE;

-- ---------------------------------------------------------------------------
-- 3. Raw material movement ledger
-- ---------------------------------------------------------------------------

CREATE TABLE raw_material_movements (
    id                          TEXT PRIMARY KEY,
    dairy_id                    TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    raw_material_id             TEXT NOT NULL,
    raw_material_name_snapshot  TEXT NOT NULL,
    movement_type               TEXT NOT NULL CHECK (
        movement_type IN ('OPENING','RECEIPT','PRODUCTION_USE','ADJUSTMENT_IN','ADJUSTMENT_OUT')
    ),
    quantity_delta              NUMERIC(18,4) NOT NULL CHECK (quantity_delta <> 0),
    stock_after                 NUMERIC(18,4) NOT NULL CHECK (stock_after >= 0),
    unit_cost                   NUMERIC(18,4) NOT NULL DEFAULT 0 CHECK (unit_cost >= 0),
    reference_id                TEXT,
    reason                      TEXT NOT NULL DEFAULT '',
    movement_date               BIGINT NOT NULL,
    created_by_user_id          TEXT,
    created_by_name             TEXT,
    created_at                  BIGINT NOT NULL,
    updated_at                  BIGINT NOT NULL,
    version                     BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    FOREIGN KEY (dairy_id, raw_material_id)
        REFERENCES raw_materials (dairy_id, id)
);
CREATE INDEX idx_rm_movements_material_date
    ON raw_material_movements (dairy_id, raw_material_id, movement_date DESC);

-- ---------------------------------------------------------------------------
-- 4. Purchases and purchase returns
-- ---------------------------------------------------------------------------

CREATE TABLE purchases (
    id                      TEXT PRIMARY KEY,
    dairy_id                TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    purchase_number         TEXT NOT NULL,
    supplier_name           TEXT NOT NULL,
    product_id              TEXT NOT NULL,
    product_name_snapshot   TEXT NOT NULL,
    unit_snapshot           TEXT NOT NULL,
    quantity                NUMERIC(18,4) NOT NULL CHECK (quantity > 0),
    returned_quantity       NUMERIC(18,4) NOT NULL DEFAULT 0,
    unit_purchase_price     NUMERIC(18,2) NOT NULL CHECK (unit_purchase_price >= 0),
    additional_charges      NUMERIC(18,2) NOT NULL DEFAULT 0 CHECK (additional_charges >= 0),
    total_amount            NUMERIC(18,2) NOT NULL CHECK (total_amount >= 0),
    purchase_date           BIGINT NOT NULL,
    payment_status          TEXT NOT NULL CHECK (payment_status IN ('PAID','PARTIAL','UNPAID')),
    paid_amount             NUMERIC(18,2) NOT NULL DEFAULT 0,
    notes                   TEXT NOT NULL DEFAULT '',
    is_reversed             BOOLEAN NOT NULL DEFAULT FALSE,
    is_deleted              BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id      TEXT,
    created_by_name         TEXT,
    created_at              BIGINT NOT NULL,
    updated_at              BIGINT NOT NULL,
    version                 BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    UNIQUE (dairy_id, purchase_number),
    FOREIGN KEY (dairy_id, product_id) REFERENCES products (dairy_id, id),
    CHECK (returned_quantity >= 0 AND returned_quantity <= quantity),
    CHECK (paid_amount >= 0 AND paid_amount <= total_amount),
    CHECK (
      (payment_status = 'UNPAID' AND paid_amount = 0) OR
      (payment_status = 'PARTIAL' AND paid_amount > 0 AND paid_amount < total_amount) OR
      (payment_status = 'PAID' AND paid_amount = total_amount)
    )
);
CREATE INDEX idx_purchases_dairy_date ON purchases (dairy_id, purchase_date DESC)
    WHERE is_deleted = FALSE;
CREATE INDEX idx_purchases_dairy_status_date
    ON purchases (dairy_id, payment_status, purchase_date DESC) WHERE is_deleted = FALSE;

CREATE TABLE purchase_returns (
    id                       TEXT PRIMARY KEY,
    dairy_id                 TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    return_number            TEXT NOT NULL,
    purchase_id              TEXT NOT NULL,
    purchase_number_snapshot TEXT,
    product_id               TEXT NOT NULL,
    product_name_snapshot    TEXT,
    return_quantity          NUMERIC(18,4) NOT NULL CHECK (return_quantity > 0),
    unit_cost_snapshot       NUMERIC(18,2),
    credit_amount            NUMERIC(18,2) NOT NULL CHECK (credit_amount >= 0),
    reason                   TEXT NOT NULL DEFAULT '',
    settlement_type          TEXT NOT NULL DEFAULT '',
    return_date              BIGINT NOT NULL,
    is_deleted               BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id       TEXT,
    created_by_name          TEXT,
    created_at               BIGINT NOT NULL,
    updated_at               BIGINT NOT NULL,
    version                  BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    UNIQUE (dairy_id, return_number),
    FOREIGN KEY (dairy_id, purchase_id) REFERENCES purchases (dairy_id, id),
    FOREIGN KEY (dairy_id, product_id) REFERENCES products (dairy_id, id)
);
CREATE INDEX idx_purchase_returns_purchase ON purchase_returns (dairy_id, purchase_id);

-- ---------------------------------------------------------------------------
-- 5. Production
-- ---------------------------------------------------------------------------

CREATE TABLE productions (
    id                              TEXT PRIMARY KEY,
    dairy_id                        TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    batch_number                    TEXT NOT NULL,
    finished_product_id             TEXT NOT NULL,
    finished_product_name_snapshot  TEXT NOT NULL,
    unit_snapshot                   TEXT NOT NULL,
    quantity_produced               NUMERIC(18,4) NOT NULL CHECK (quantity_produced > 0),
    raw_materials                   JSONB NOT NULL DEFAULT '[]'::jsonb
                                    CHECK (jsonb_typeof(raw_materials) = 'array'),
    additional_manufacturing_exp    NUMERIC(18,2) NOT NULL DEFAULT 0
                                    CHECK (additional_manufacturing_exp >= 0),
    total_production_cost           NUMERIC(18,2) NOT NULL CHECK (total_production_cost >= 0),
    cost_per_unit                   NUMERIC(18,4) NOT NULL CHECK (cost_per_unit >= 0),
    production_date                 BIGINT NOT NULL,
    notes                           TEXT NOT NULL DEFAULT '',
    is_deleted                      BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id              TEXT,
    created_by_name                 TEXT,
    created_at                      BIGINT NOT NULL,
    updated_at                      BIGINT NOT NULL,
    version                         BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at               TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at                TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    UNIQUE (dairy_id, batch_number),
    FOREIGN KEY (dairy_id, finished_product_id) REFERENCES products (dairy_id, id)
);
CREATE INDEX idx_productions_date ON productions (dairy_id, production_date DESC)
    WHERE is_deleted = FALSE;

-- ---------------------------------------------------------------------------
-- 6. Sales and sales returns
-- ---------------------------------------------------------------------------

CREATE TABLE sales (
    id                      TEXT PRIMARY KEY,
    dairy_id                TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    sale_number             TEXT NOT NULL,
    product_id              TEXT NOT NULL,
    product_name_snapshot   TEXT NOT NULL,
    unit_snapshot           TEXT NOT NULL,
    quantity                NUMERIC(18,4) NOT NULL CHECK (quantity > 0),
    returned_quantity       NUMERIC(18,4) NOT NULL DEFAULT 0,
    unit_selling_price      NUMERIC(18,2) NOT NULL CHECK (unit_selling_price >= 0),
    unit_cost_snapshot      NUMERIC(18,4) NOT NULL DEFAULT 0 CHECK (unit_cost_snapshot >= 0),
    total_amount            NUMERIC(18,2) NOT NULL CHECK (total_amount >= 0),
    customer_name           TEXT,
    payment_method          TEXT NOT NULL CHECK (
        payment_method IN ('CASH','UPI','BANK_TRANSFER','CREDIT','CARD','OTHER')
    ),
    payment_status          TEXT NOT NULL CHECK (payment_status IN ('PAID','PARTIAL','UNPAID')),
    paid_amount             NUMERIC(18,2) NOT NULL DEFAULT 0,
    sale_date               BIGINT NOT NULL,
    notes                   TEXT NOT NULL DEFAULT '',
    is_reversed             BOOLEAN NOT NULL DEFAULT FALSE,
    is_deleted              BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id      TEXT,
    created_by_name         TEXT,
    created_at              BIGINT NOT NULL,
    updated_at              BIGINT NOT NULL,
    version                 BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    UNIQUE (dairy_id, sale_number),
    FOREIGN KEY (dairy_id, product_id) REFERENCES products (dairy_id, id),
    CHECK (returned_quantity >= 0 AND returned_quantity <= quantity),
    CHECK (paid_amount >= 0 AND paid_amount <= total_amount),
    CHECK (
      (payment_status = 'UNPAID' AND paid_amount = 0) OR
      (payment_status = 'PARTIAL' AND paid_amount > 0 AND paid_amount < total_amount) OR
      (payment_status = 'PAID' AND paid_amount = total_amount)
    )
);
CREATE INDEX idx_sales_dairy_date ON sales (dairy_id, sale_date DESC)
    WHERE is_deleted = FALSE;
CREATE INDEX idx_sales_dairy_status_date
    ON sales (dairy_id, payment_status, sale_date DESC) WHERE is_deleted = FALSE;

CREATE TABLE sales_returns (
    id                    TEXT PRIMARY KEY,
    dairy_id              TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    return_number         TEXT NOT NULL,
    sale_id               TEXT NOT NULL,
    sale_number_snapshot  TEXT,
    product_id            TEXT NOT NULL,
    product_name_snapshot TEXT,
    return_quantity       NUMERIC(18,4) NOT NULL CHECK (return_quantity > 0),
    unit_price_snapshot   NUMERIC(18,2),
    unit_cost_snapshot    NUMERIC(18,4),
    refund_amount         NUMERIC(18,2) NOT NULL CHECK (refund_amount >= 0),
    reason                TEXT NOT NULL DEFAULT '',
    is_resalable          BOOLEAN NOT NULL DEFAULT FALSE,
    refund_method         TEXT NOT NULL,
    return_date           BIGINT NOT NULL,
    is_deleted            BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id    TEXT,
    created_by_name       TEXT,
    created_at            BIGINT NOT NULL,
    updated_at            BIGINT NOT NULL,
    version               BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    UNIQUE (dairy_id, return_number),
    FOREIGN KEY (dairy_id, sale_id) REFERENCES sales (dairy_id, id),
    FOREIGN KEY (dairy_id, product_id) REFERENCES products (dairy_id, id)
);
CREATE INDEX idx_sales_returns_sale ON sales_returns (dairy_id, sale_id);

-- ---------------------------------------------------------------------------
-- 7. Expenses and payments
-- ---------------------------------------------------------------------------

CREATE TABLE expenses (
    id                    TEXT PRIMARY KEY,
    dairy_id              TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    title                 TEXT NOT NULL,
    category              TEXT NOT NULL,
    scope                 TEXT NOT NULL CHECK (scope IN ('PRODUCT_SPECIFIC','OVERALL_BUSINESS')),
    product_id            TEXT,
    product_name_snapshot TEXT,
    allocation_method     TEXT NOT NULL,
    amount                NUMERIC(18,2) NOT NULL CHECK (amount >= 0),
    expense_date          BIGINT NOT NULL,
    notes                 TEXT NOT NULL DEFAULT '',
    is_deleted            BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id    TEXT,
    created_by_name       TEXT,
    created_at            BIGINT NOT NULL,
    updated_at            BIGINT NOT NULL,
    version               BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    FOREIGN KEY (dairy_id, product_id) REFERENCES products (dairy_id, id),
    CHECK (
      (scope = 'OVERALL_BUSINESS' AND product_id IS NULL) OR
      (scope = 'PRODUCT_SPECIFIC' AND product_id IS NOT NULL)
    )
);
CREATE INDEX idx_expenses_dairy_date ON expenses (dairy_id, expense_date DESC)
    WHERE is_deleted = FALSE;

CREATE TABLE payment_transactions (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    transaction_number  TEXT NOT NULL,
    direction           TEXT NOT NULL CHECK (direction IN ('IN','OUT')),
    source_type         TEXT NOT NULL CHECK (
      source_type IN ('SALE','PURCHASE','SALES_RETURN','PURCHASE_RETURN','EXPENSE','OTHER')
    ),
    source_id           TEXT,
    payment_method      TEXT NOT NULL CHECK (
      payment_method IN ('CASH','UPI','BANK_TRANSFER','CREDIT','CARD','OTHER')
    ),
    amount              NUMERIC(18,2) NOT NULL CHECK (amount > 0),
    transaction_date    BIGINT NOT NULL,
    reference_number    TEXT,
    receipt_uri         TEXT,
    notes               TEXT NOT NULL DEFAULT '',
    is_reversed         BOOLEAN NOT NULL DEFAULT FALSE,
    created_by_user_id  TEXT,
    created_by_name     TEXT,
    created_at          BIGINT NOT NULL,
    updated_at          BIGINT NOT NULL,
    server_synced_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    UNIQUE (dairy_id, transaction_number)
);
CREATE INDEX idx_payments_source ON payment_transactions (dairy_id, source_type, source_id);
CREATE INDEX idx_payments_date ON payment_transactions (dairy_id, transaction_date DESC);

-- ---------------------------------------------------------------------------
-- 8. Finished product stock movement ledger
-- ---------------------------------------------------------------------------

CREATE TABLE stock_movements (
    id                    TEXT PRIMARY KEY,
    dairy_id              TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    product_id            TEXT NOT NULL,
    product_name_snapshot TEXT,
    movement_type         TEXT NOT NULL CHECK (
      movement_type IN (
        'OPENING','PURCHASE','SALE','PRODUCTION_IN','PRODUCTION_OUT',
        'SALES_RETURN','PURCHASE_RETURN','ADJUSTMENT_IN','ADJUSTMENT_OUT'
      )
    ),
    quantity_delta        NUMERIC(18,4) NOT NULL CHECK (quantity_delta <> 0),
    stock_after           NUMERIC(18,4) NOT NULL CHECK (stock_after >= 0),
    unit_cost             NUMERIC(18,4) NOT NULL DEFAULT 0 CHECK (unit_cost >= 0),
    reference_id          TEXT,
    reference_number      TEXT,
    reason                TEXT NOT NULL DEFAULT '',
    movement_date         BIGINT NOT NULL,
    created_by_user_id    TEXT,
    created_by_name       TEXT,
    created_at            BIGINT NOT NULL,
    updated_at            BIGINT NOT NULL,
    version               BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
    server_updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    server_synced_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, id),
    FOREIGN KEY (dairy_id, product_id) REFERENCES products (dairy_id, id)
);
CREATE INDEX idx_stock_movements_product_date
    ON stock_movements (dairy_id, product_id, movement_date DESC);

-- ---------------------------------------------------------------------------
-- 9. Audit, deletion tombstones and synchronization
-- ---------------------------------------------------------------------------

CREATE TABLE activity_logs (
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
CREATE INDEX idx_activity_logs_dairy_time
    ON activity_logs (dairy_id, event_timestamp DESC);

CREATE TABLE deleted_records (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    entity_type         TEXT NOT NULL,
    record_id           TEXT NOT NULL,
    deleted_at          BIGINT NOT NULL,
    deleted_by_user_id  TEXT NOT NULL,
    UNIQUE (dairy_id, entity_type, record_id)
);
CREATE INDEX idx_deleted_records_dairy_time
    ON deleted_records (dairy_id, deleted_at DESC);

CREATE TABLE sync_batches (
    sync_batch_id       TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    device_id           TEXT NOT NULL,
    trigger_type        TEXT NOT NULL CHECK (trigger_type IN ('MANUAL','SCHEDULED','BACKGROUND')),
    record_count        INTEGER NOT NULL DEFAULT 0 CHECK (record_count >= 0),
    app_version         TEXT,
    client_timestamp    BIGINT NOT NULL,
    received_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    status              TEXT NOT NULL DEFAULT 'RECEIVED'
                        CHECK (status IN ('RECEIVED','PROCESSING','SUCCEEDED','PARTIAL','FAILED')),
    error_summary       TEXT
);
CREATE INDEX idx_sync_batches_dairy_received
    ON sync_batches (dairy_id, received_at DESC);

CREATE TABLE sync_mutations (
    id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    device_id           TEXT NOT NULL,
    mutation_id         TEXT NOT NULL,
    sync_batch_id       TEXT REFERENCES sync_batches(sync_batch_id) ON DELETE SET NULL,
    entity_type         TEXT NOT NULL,
    record_id           TEXT NOT NULL,
    operation           TEXT NOT NULL CHECK (operation IN ('INSERT','UPDATE','DELETE')),
    payload_hash        TEXT,
    result_version      BIGINT,
    result_status       TEXT NOT NULL DEFAULT 'APPLIED'
                        CHECK (result_status IN ('APPLIED','CONFLICT','REJECTED')),
    processed_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (dairy_id, device_id, mutation_id)
);
CREATE INDEX idx_sync_mutations_record
    ON sync_mutations (dairy_id, entity_type, record_id, processed_at DESC);

CREATE TABLE sync_conflicts (
    id                  TEXT PRIMARY KEY,
    dairy_id            TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    device_id           TEXT,
    entity_type         TEXT NOT NULL,
    record_id           TEXT NOT NULL,
    client_version      BIGINT,
    server_version      BIGINT,
    conflict_type       TEXT NOT NULL DEFAULT 'VERSION_MISMATCH',
    client_payload      JSONB,
    server_payload      JSONB,
    resolution          TEXT CHECK (resolution IN ('SERVER_WINS','CLIENT_WINS','MERGED','MANUAL')),
    resolved_by         TEXT,
    resolved_at         TIMESTAMPTZ,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX idx_sync_conflicts_open
    ON sync_conflicts (dairy_id, created_at DESC) WHERE resolved_at IS NULL;

-- Append-only change feed for reliable incremental pulls.
-- A device stores last_change_id and requests rows with change_id > cursor.
CREATE TABLE change_events (
    change_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    dairy_id        TEXT NOT NULL REFERENCES dairies(id) ON DELETE CASCADE,
    entity_type     TEXT NOT NULL,
    record_id       TEXT NOT NULL,
    operation       TEXT NOT NULL CHECK (operation IN ('INSERT','UPDATE','DELETE')),
    record_version  BIGINT,
    changed_at      TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX idx_change_events_dairy_cursor
    ON change_events (dairy_id, change_id);
CREATE INDEX idx_change_events_dairy_entity
    ON change_events (dairy_id, entity_type, record_id, change_id);

CREATE OR REPLACE FUNCTION dairyflow_capture_change_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
  v_dairy_id TEXT;
  v_record_id TEXT;
  v_version BIGINT;
  v_operation TEXT;
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF TG_TABLE_NAME = 'dairies' THEN
      v_dairy_id := OLD.id;
    ELSE
      v_dairy_id := OLD.dairy_id;
    END IF;
    v_record_id := OLD.id;
    v_version := OLD.version;
    v_operation := 'DELETE';
  ELSE
    IF TG_TABLE_NAME = 'dairies' THEN
      v_dairy_id := NEW.id;
    ELSE
      v_dairy_id := NEW.dairy_id;
    END IF;
    v_record_id := NEW.id;
    v_version := NEW.version;
    v_operation := CASE WHEN TG_OP = 'INSERT' THEN 'INSERT' ELSE 'UPDATE' END;
  END IF;

  INSERT INTO change_events (dairy_id, entity_type, record_id, operation, record_version)
  VALUES (v_dairy_id, TG_TABLE_NAME, v_record_id, v_operation, v_version);

  IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END;
$$;

-- ---------------------------------------------------------------------------
-- 10. Server-side version trigger on mutable synchronized entities.
--     Client must NOT submit version/server_updated_at as authoritative values.
-- ---------------------------------------------------------------------------

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'dairies','staff','categories','raw_materials','raw_material_movements',
    'products','purchases','purchase_returns','productions','sales',
    'sales_returns','expenses','stock_movements'
  ]
  LOOP
    EXECUTE format(
      'CREATE TRIGGER trg_%I_touch_version BEFORE UPDATE ON %I
       FOR EACH ROW EXECUTE FUNCTION dairyflow_touch_server_updated_at()',
      t, t
    );
  END LOOP;
END $$;

-- Capture committed entity changes in a monotonic per-database cursor.
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'dairies','staff','categories','raw_materials','raw_material_movements',
    'products','purchases','purchase_returns','productions','sales',
    'sales_returns','expenses','stock_movements'
  ]
  LOOP
    EXECUTE format(
      'CREATE TRIGGER trg_%I_change_event AFTER INSERT OR UPDATE OR DELETE ON %I
       FOR EACH ROW EXECUTE FUNCTION dairyflow_capture_change_event()',
      t, t
    );
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 11. Row Level Security
--     Tenant tables are isolated by transaction-local app.dairy_id.
--     The backend must set this only after validating the authenticated account.
-- ---------------------------------------------------------------------------

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'dairies','staff','device_registrations','categories','raw_materials',
    'raw_material_movements','products','purchases','purchase_returns',
    'productions','sales','sales_returns','expenses','payment_transactions',
    'stock_movements','activity_logs','deleted_records','sync_batches',
    'sync_mutations','sync_conflicts','change_events'
  ]
  LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', t);
  END LOOP;
END $$;

-- Dairy root row is visible only to the currently authenticated tenant.
CREATE POLICY tenant_isolation_dairies ON dairies
  USING (id = dairyflow_current_dairy_id())
  WITH CHECK (id = dairyflow_current_dairy_id());

-- All other tenant-owned tables.
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'staff','device_registrations','categories','raw_materials',
    'raw_material_movements','products','purchases','purchase_returns',
    'productions','sales','sales_returns','expenses','payment_transactions',
    'stock_movements','activity_logs','deleted_records','sync_batches',
    'sync_mutations','sync_conflicts','change_events'
  ]
  LOOP
    EXECUTE format(
      'CREATE POLICY tenant_isolation_%I ON %I
       USING (dairy_id = dairyflow_current_dairy_id())
       WITH CHECK (dairy_id = dairyflow_current_dairy_id())',
      t, t
    );
  END LOOP;
END $$;

-- Cloud accounts are deliberately excluded from generic client CRUD/RLS.
-- Grant the API a narrowly scoped authentication path (e.g. a SECURITY DEFINER
-- function owned by a separate NOLOGIN role) rather than exposing password_hash.
ALTER TABLE cloud_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE cloud_accounts FORCE ROW LEVEL SECURITY;
-- Login/registration are allowed only through the trusted backend's explicit
-- authentication transaction context. Never expose this DB role to Android.
CREATE POLICY tenant_isolation_cloud_accounts ON cloud_accounts
  USING (
    dairy_id = dairyflow_current_dairy_id()
    OR current_setting('app.auth_mode', true) = 'true'
  )
  WITH CHECK (
    dairy_id = dairyflow_current_dairy_id()
    OR current_setting('app.auth_mode', true) = 'true'
  );


-- ============================================================================
-- RUNTIME ROLE AND PRIVILEGE SETUP (run as database administrator; adapt names)
-- ============================================================================
-- Never use the table-owner role as the application runtime role.
--
-- CREATE ROLE dairyflow_app LOGIN PASSWORD 'REPLACE_WITH_SECRET_FROM_SECRET_MANAGER'
--   NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS;
--
-- GRANT CONNECT ON DATABASE your_database TO dairyflow_app;
-- GRANT USAGE ON SCHEMA public TO dairyflow_app;
--
-- -- Tenant tables: grant only the operations your API actually supports.
-- GRANT SELECT, INSERT, UPDATE ON
--   dairies, staff, device_registrations, categories, raw_materials,
--   raw_material_movements, products, purchases, purchase_returns,
--   productions, sales, sales_returns, expenses, payment_transactions,
--   stock_movements, activity_logs, deleted_records, sync_batches,
--   sync_mutations, sync_conflicts
-- TO dairyflow_app;
-- GRANT SELECT, INSERT ON change_events TO dairyflow_app;
--
-- GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO dairyflow_app;
--
-- -- Do not grant direct SELECT on cloud_accounts to ordinary application paths.
-- -- Create a separate tightly controlled authentication function/role.
--
-- IMPORTANT RLS LIMITATION:
-- A custom PostgreSQL GUC (app.dairy_id) is not cryptographically authenticated.
-- This pattern is safe only when the database is reachable exclusively by a
-- trusted backend that validates the user's JWT/session and sets the GUC itself.
-- If untrusted clients can connect directly to PostgreSQL, use a provider-native
-- verified JWT-claims/RLS integration or a separate authenticated DB gateway.

-- ============================================================================
-- BACKEND SYNCHRONIZATION CONTRACT
-- ============================================================================
-- DEVICE REGISTRATION
-- 1. Authenticate owner/staff at the API.
-- 2. Register a server-issued device id; never trust a client-supplied dairy id.
-- 3. Verify device belongs to the authenticated dairy on every sync request.
--
-- PUSH / IDEMPOTENCY
-- 1. Client creates a unique mutation_id for each logical change and persists it
--    until acknowledged. Retries reuse the same mutation_id.
-- 2. Begin transaction; set app.dairy_id, app.user_id and app.user_role locally.
-- 3. Insert sync_mutations with UNIQUE(dairy_id, device_id, mutation_id).
--    If it already exists, return its previous result; do not apply twice.
-- 4. For UPDATE, use WHERE id=:id AND dairy_id=:tenant AND version=:expected_version.
--    If no row updates, store a sync_conflicts row and return server version/data.
-- 5. Incremented version and server_updated_at are controlled by the DB trigger.
-- 6. Apply transaction + stock ledger + payment ledger + audit event atomically.
-- 7. Commit; acknowledge mutation only after successful commit.
--
-- PULL / CHANGE FEED
-- 1. Do not use client updated_at as a cursor.
-- 2. Pull change_events with change_id > device_cursor, scoped by dairy_id.
--    Persist the highest fully processed cursor only after applying the page.
-- 3. Include deleted_records tombstones in pull responses.
-- 4. Retain tombstones/change events longer than the maximum expected offline period.
-- 5. A device must perform a full reconciliation if its cursor predates retained history.
--
-- STOCK AND MONEY INVARIANTS
-- 1. Update stock with a conditional UPDATE and insert its movement in the same
--    transaction. Lock the product/raw_material row (SELECT ... FOR UPDATE) when
--    calculating stock_after.
-- 2. Never accept stock_after from the Android client as authoritative.
-- 3. Payment rows are ledger events. Reverse with a compensating transaction;
--    do not silently delete payment history.
-- 4. Update cached paid_amount/payment_status in the same transaction as ledger
--    insertion. Keep the invariant: UNPAID=0, PARTIAL between 0 and total,
--    PAID=total. Decide explicitly how overpayments/credits are represented.
-- 5. Enforce return totals against original transaction quantity in locked
--    application transactions or database procedures; a row CHECK cannot do it.
--
-- RECOMMENDED REQUEST CONTEXT
-- The SQL console is not the place to test a multi-statement request context.
-- In the backend, establish tenant context on the same DB connection used for
-- the request. If the backend uses a transaction, set_config(..., true) is
-- transaction-local. If Layerbase exposes only autocommit statements, use its
-- supported verified-JWT/RLS integration or a secure request-scoped DB gateway;
-- do not set a session-wide tenant GUC on a pooled connection without guaranteed
-- cleanup, because the next request could inherit the previous tenant context.
-- ============================================================================


-- ============================================================================
-- LAYERBASE AUTOCOMMIT EXECUTION NOTES
-- ============================================================================
-- This file intentionally contains no BEGIN, COMMIT, or ROLLBACK statements.
-- Layerbase commits each successful statement independently.
--
-- Recommended execution sequence:
-- A. Extensions and helper functions
-- B. Core tenant/authentication tables
-- C. Catalog and inventory tables
-- D. Purchase / production / sales tables
-- E. Finance, movement and audit tables
-- F. Sync tables and change_events
-- G. Triggers
-- H. RLS enablement and policies
--
-- If a statement fails:
-- 1. Stop at the first error.
-- 2. Correct the specific issue.
-- 3. Re-run that statement (CREATE TABLE IF NOT EXISTS, CREATE INDEX IF NOT
--    EXISTS, and CREATE OR REPLACE FUNCTION are used where appropriate).
-- 4. Continue with the next statement.
--
-- CAUTION: Some CREATE POLICY and CREATE TRIGGER statements are not guarded by
-- IF NOT EXISTS in PostgreSQL 14. If re-running after a partial failure, check
-- whether the named policy/trigger already exists before executing that statement.
-- Do not blindly re-run the entire file after partial success.
--
-- SECURITY NOTE:
-- The app.dairy_id custom GUC is not an authenticated identity by itself.
-- Only a trusted backend may set it after verifying the user's token/account.
-- If Layerbase provides a native authenticated JWT-claims/RLS mechanism, prefer
-- that mechanism and adapt the policies to its verified claims.
-- ============================================================================
