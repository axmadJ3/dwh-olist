CREATE TABLE IF NOT EXISTS dds.dim_date (
    date_key int PRIMARY KEY,
    full_date date NOT NULL UNIQUE,
    calendar_year int NOT NULL,
    calendar_quarter int NOT NULL,
    month_no int NOT NULL,
    month_name text NOT NULL,
    day_of_month int NOT NULL,
    iso_dow int NOT NULL,
    day_name text NOT NULL,
    iso_week int NOT NULL,
    is_weekend boolean NOT NULL
);

CREATE TABLE IF NOT EXISTS dds.dim_customer (
    customer_sk int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id uuid NOT NULL UNIQUE,     -- бизнес-ключ
    customer_unique_id uuid NOT NULL,
    customer_zip_code_prefix char(5) NOT NULL,
    customer_city text NOT NULL,
    customer_state char(2) NOT NULL,
    is_deleted boolean NOT NULL DEFAULT false,
    row_hash varchar(32) NOT NULL,
    created_step_id int NOT NULL,
    updated_step_id int NOT NULL,
    created_at timestamptz NOT NULL,
    updated_at timestamptz NOT NULL
);

CREATE TABLE IF NOT EXISTS dds.dim_seller (
    seller_sk int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    seller_id uuid NOT NULL UNIQUE,
    seller_zip_code_prefix char(5) NOT NULL,
    seller_city text NOT NULL,
    seller_state char(2) NOT NULL,
    is_deleted boolean NOT NULL DEFAULT false,
    row_hash varchar(32) NOT NULL,
    created_step_id int NOT NULL,
    updated_step_id int NOT NULL,
    created_at timestamptz NOT NULL,
    updated_at timestamptz NOT NULL
);

CREATE TABLE IF NOT EXISTS dds.dim_product_scd2 (
    product_sk int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id uuid NOT NULL,
    product_category_name text,
    product_category_name_english text,
    product_photos_qty int,
    product_weight_g numeric,
    product_length_cm numeric,
    product_height_cm numeric,
    product_width_cm numeric,
    row_hash varchar(32) NOT NULL,
    valid_from timestamptz NOT NULL,
    valid_to timestamptz,
    is_current boolean NOT NULL,
    created_step_id int NOT NULL,
    closed_step_id int,

    CONSTRAINT dim_product_scd2_period_chk
        CHECK (valid_to IS NULL OR valid_to > valid_from),
    CONSTRAINT dim_product_scd2_current_chk
        CHECK (is_current = (valid_to IS NULL)),
    CONSTRAINT dim_product_scd2_valid_range
        CHECK (valid_to IS NULL OR valid_from < valid_to)
);

CREATE UNIQUE INDEX IF NOT EXISTS ux_dim_product_scd2_current
    ON dds.dim_product_scd2 (product_id) WHERE is_current;

CREATE TABLE IF NOT EXISTS dds.fact_order_item (
    order_item_sk bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id uuid NOT NULL,
    order_item_id int NOT NULL,
    customer_sk int NOT NULL REFERENCES dds.dim_customer (customer_sk),
    seller_sk int NOT NULL REFERENCES dds.dim_seller (seller_sk),
    product_sk int NOT NULL REFERENCES dds.dim_product_scd2 (product_sk),
    purchase_date_key int NOT NULL REFERENCES dds.dim_date (date_key),
    delivered_date_key int REFERENCES dds.dim_date (date_key),
    estimated_delivery_date_key int REFERENCES dds.dim_date (date_key),
    order_status text,
    order_purchase_ts timestamp,
    order_delivered_customer_ts timestamp,
    order_estimated_delivery_ts timestamp,
    price numeric(12,2),
    freight_value numeric(12,2),
    is_deleted boolean NOT NULL DEFAULT false,
    row_hash varchar(32) NOT NULL,
    created_step_id int NOT NULL,
    updated_step_id int NOT NULL,
    created_at timestamptz NOT NULL,
    updated_at timestamptz NOT NULL,
    UNIQUE (order_id, order_item_id)
);

CREATE INDEX IF NOT EXISTS ix_fact_order_item_product  ON dds.fact_order_item (product_sk);
CREATE INDEX IF NOT EXISTS ix_fact_order_item_customer ON dds.fact_order_item (customer_sk);
CREATE INDEX IF NOT EXISTS ix_fact_order_item_seller   ON dds.fact_order_item (seller_sk);
CREATE INDEX IF NOT EXISTS ix_fact_order_item_date     ON dds.fact_order_item (purchase_date_key);

CREATE TABLE IF NOT EXISTS dds.fact_payment (
    payment_sk bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id uuid NOT NULL,
    payment_sequential int NOT NULL,
    customer_sk int NOT NULL REFERENCES dds.dim_customer (customer_sk),
    purchase_date_key int NOT NULL REFERENCES dds.dim_date (date_key),
    payment_type text,
    payment_installments int,
    payment_value numeric(12,2),
    is_deleted boolean NOT NULL DEFAULT false,
    row_hash varchar(32) NOT NULL,
    created_step_id int NOT NULL,
    updated_step_id int NOT NULL,
    created_at timestamptz NOT NULL,
    updated_at timestamptz NOT NULL,
    UNIQUE (order_id, payment_sequential)
);

CREATE INDEX IF NOT EXISTS ix_fact_payment_customer ON dds.fact_payment (customer_sk);
CREATE INDEX IF NOT EXISTS ix_fact_payment_date     ON dds.fact_payment (purchase_date_key);
