CREATE OR REPLACE PROCEDURE etl.load_dds_fact_order_item(
    p_batch  text,
    p_run_id int DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_run_id int := p_run_id;
    v_own_run boolean := false;
    v_step_id int;
    v_loaded_at timestamptz;
    v_read int := 0;
    v_ins int := 0;
    v_upd int := 0;
    v_rej int := 0;
    v_miss int := 0;
    v_error text;
BEGIN
    IF v_run_id IS NULL THEN
        INSERT INTO audit.run (batch_name) VALUES (p_batch)
        RETURNING run_id INTO v_run_id;
        v_own_run := true;
    END IF;

    INSERT INTO audit.run_step (run_id, stage, table_name)
    VALUES (v_run_id, 'load_dds', 'fact_order_item')
    RETURNING step_id INTO v_step_id;

    SELECT started_at INTO v_loaded_at FROM audit.run WHERE run_id = v_run_id;
    COMMIT;

    BEGIN
        PERFORM etl.assert_prev_stage('load_ods', 'orders', p_batch, v_run_id);
        PERFORM etl.assert_prev_stage('load_ods', 'order_items', p_batch, v_run_id);

        CREATE TEMPORARY TABLE tmp_fact_item ON COMMIT DROP AS
        WITH j AS (
            SELECT
                i.order_id,
                i.order_item_id::int AS order_item_id,
                o.order_id IS NOT NULL AS has_order,
                coalesce(f.customer_sk, c.customer_sk) AS customer_sk,
                coalesce(f.seller_sk, s.seller_sk) AS seller_sk,
                coalesce(f.product_sk, p.product_sk) AS product_sk,
                to_char(o.order_purchase_timestamp, 'YYYYMMDD')::int AS purchase_date_key,
                to_char(o.order_delivered_customer_date, 'YYYYMMDD')::int AS delivered_date_key,
                to_char(o.order_estimated_delivery_date, 'YYYYMMDD')::int AS estimated_delivery_date_key,
                o.order_status,
                o.order_purchase_timestamp AS order_purchase_ts,
                o.order_delivered_customer_date AS order_delivered_customer_ts,
                o.order_estimated_delivery_date AS order_estimated_delivery_ts,
                i.price::numeric(12,2) AS price,
                i.freight_value::numeric(12,2) AS freight_value,
                (i.is_deleted OR coalesce(o.is_deleted, false)) AS is_deleted
            FROM ods.ods_order_item i
                LEFT JOIN ods.ods_order o ON o.order_id = i.order_id
                LEFT JOIN dds.dim_customer c ON c.customer_id = o.customer_id
                LEFT JOIN dds.dim_seller s ON s.seller_id = i.seller_id
                LEFT JOIN dds.dim_product_scd2 p ON p.product_id = i.product_id AND p.is_current
                LEFT JOIN dds.fact_order_item f ON f.order_id = i.order_id
                    AND f.order_item_id = i.order_item_id
        )
        SELECT j.*,
               CASE WHEN NOT j.has_order
                        OR j.customer_sk IS NULL
                        OR j.seller_sk IS NULL
                        OR j.product_sk IS NULL
                        OR j.purchase_date_key IS NULL
                    THEN 'FACT_ITEM_DIM_MISSING'
               END AS rule_code,
               md5(concat_ws('|',
                   coalesce(j.order_status, '~'),
                   coalesce(j.order_purchase_ts::text, '~'),
                   coalesce(j.order_delivered_customer_ts::text, '~'),
                   coalesce(j.order_estimated_delivery_ts::text, '~'),
                   coalesce(j.price::text, '~'),
                   coalesce(j.freight_value::text, '~'),
                   j.is_deleted::text)) AS row_hash
        FROM j;

        SELECT count(*) INTO v_read FROM tmp_fact_item;

        INSERT INTO audit.reject (
            step_id, table_name, rule_code, business_key, source_row, rejected_at)
        SELECT v_step_id, 'fact_order_item', t.rule_code,
               t.order_id::text || '/' || t.order_item_id::text,
               to_jsonb(t), v_loaded_at
        FROM tmp_fact_item t
        WHERE t.rule_code IS NOT NULL;
        GET DIAGNOSTICS v_rej = ROW_COUNT;

        WITH up AS (
            INSERT INTO dds.fact_order_item (
                order_id,
                order_item_id,
                customer_sk,
                seller_sk,
                product_sk,
                purchase_date_key,
                delivered_date_key,
                estimated_delivery_date_key,
                order_status,
                order_purchase_ts,
                order_delivered_customer_ts,
                order_estimated_delivery_ts,
                price,
                freight_value,
                is_deleted,
                row_hash,
                created_step_id,
                updated_step_id,
                created_at,
                updated_at)
            SELECT
                t.order_id,
                t.order_item_id,
                t.customer_sk,
                t.seller_sk,
                t.product_sk,
                t.purchase_date_key,
                t.delivered_date_key,
                t.estimated_delivery_date_key,
                t.order_status,
                t.order_purchase_ts,
                t.order_delivered_customer_ts,
                t.order_estimated_delivery_ts,
                t.price,
                t.freight_value,
                t.is_deleted,
                t.row_hash,
                v_step_id,
                v_step_id,
                v_loaded_at,
                v_loaded_at
            FROM tmp_fact_item t
            WHERE t.rule_code IS NULL
            ON CONFLICT (order_id, order_item_id) DO UPDATE
               SET purchase_date_key = EXCLUDED.purchase_date_key,
                   delivered_date_key = EXCLUDED.delivered_date_key,
                   estimated_delivery_date_key = EXCLUDED.estimated_delivery_date_key,
                   order_status = EXCLUDED.order_status,
                   order_purchase_ts = EXCLUDED.order_purchase_ts,
                   order_delivered_customer_ts = EXCLUDED.order_delivered_customer_ts,
                   order_estimated_delivery_ts = EXCLUDED.order_estimated_delivery_ts,
                   price = EXCLUDED.price,
                   freight_value = EXCLUDED.freight_value,
                   is_deleted = EXCLUDED.is_deleted,
                   row_hash = EXCLUDED.row_hash,
                   updated_step_id = EXCLUDED.updated_step_id,
                   updated_at = EXCLUDED.updated_at
             WHERE dds.fact_order_item.row_hash <> EXCLUDED.row_hash
            RETURNING (xmax = 0) AS inserted
        )
        SELECT count(*) FILTER (WHERE inserted),
               count(*) FILTER (WHERE NOT inserted)
          INTO v_ins, v_upd
          FROM up;

        SELECT count(*) INTO v_miss
          FROM tmp_fact_item t
         WHERE t.rule_code IS NULL
           AND NOT EXISTS (SELECT 1 FROM dds.fact_order_item f
                            WHERE f.order_id = t.order_id
                              AND f.order_item_id = t.order_item_id);
        IF v_miss > 0 THEN
            RAISE EXCEPTION 'нарушен инвариант: в таблице fact_order_item отсутствуют % исходных строк', v_miss;
        END IF;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
        v_read := 0; v_ins := 0; v_upd := 0; v_rej := 0;
    END;

    UPDATE audit.run_step
       SET status = CASE WHEN v_error IS NULL THEN 'success' ELSE 'failed' END,
           rows_read = v_read, rows_inserted = v_ins, rows_updated = v_upd, rows_rejected = v_rej,
           error_message = v_error, finished_at = clock_timestamp()
     WHERE step_id = v_step_id;

    IF v_own_run THEN
        UPDATE audit.run
           SET status = CASE WHEN v_error IS NULL THEN 'success' ELSE 'failed' END,
               finished_at = clock_timestamp()
         WHERE run_id = v_run_id;
    END IF;
    COMMIT;

    IF v_error IS NOT NULL AND v_own_run THEN
        RAISE EXCEPTION 'load_dds_fact_order_item провален: %', v_error;
    END IF;
END
$$;

