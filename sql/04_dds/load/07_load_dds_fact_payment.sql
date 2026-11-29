CREATE OR REPLACE PROCEDURE etl.load_dds_fact_payment(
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
    VALUES (v_run_id, 'load_dds', 'fact_payment')
    RETURNING step_id INTO v_step_id;

    SELECT started_at INTO v_loaded_at FROM audit.run WHERE run_id = v_run_id;
    COMMIT;

    BEGIN
        PERFORM etl.assert_prev_stage('load_ods', 'orders', p_batch, v_run_id);
        PERFORM etl.assert_prev_stage('load_ods', 'order_payments', p_batch, v_run_id);

        CREATE TEMPORARY TABLE tmp_fact_payment ON COMMIT DROP AS
        WITH j AS (
            SELECT
                pm.order_id,
                pm.payment_sequential::int AS payment_sequential,
                o.order_id IS NOT NULL AS has_order,
                coalesce(f.customer_sk, c.customer_sk) AS customer_sk,
                to_char(o.order_purchase_timestamp, 'YYYYMMDD')::int AS purchase_date_key,
                pm.payment_type,
                pm.payment_installments::int AS payment_installments,
                pm.payment_value::numeric(12,2) AS payment_value,
                (pm.is_deleted OR coalesce(o.is_deleted, false)) AS is_deleted
            FROM ods.ods_order_payment pm
                LEFT JOIN ods.ods_order o ON o.order_id = pm.order_id
                LEFT JOIN dds.dim_customer c ON c.customer_id = o.customer_id
                LEFT JOIN dds.fact_payment f ON f.order_id = pm.order_id
                    AND f.payment_sequential = pm.payment_sequential
        )
        SELECT j.*,
               CASE WHEN NOT j.has_order
                      OR j.customer_sk IS NULL
                      OR j.purchase_date_key IS NULL
                    THEN 'FACT_PAY_DIM_MISSING'
               END AS rule_code,
               md5(concat_ws('|',
                   coalesce(j.payment_type, '~'),
                   coalesce(j.payment_installments::text, '~'),
                   coalesce(j.payment_value::text, '~'),
                   j.is_deleted::text)) AS row_hash
        FROM j;

        SELECT count(*) INTO v_read FROM tmp_fact_payment;

        INSERT INTO audit.reject (
            step_id, table_name, rule_code, business_key, source_row, rejected_at)
        SELECT v_step_id, 'fact_payment', t.rule_code,
               t.order_id::text || '/' || t.payment_sequential::text,
               to_jsonb(t), v_loaded_at
        FROM tmp_fact_payment t
        WHERE t.rule_code IS NOT NULL;
        GET DIAGNOSTICS v_rej = ROW_COUNT;

        WITH up AS (
            INSERT INTO dds.fact_payment (
                order_id, payment_sequential, customer_sk, purchase_date_key,
                payment_type, payment_installments, payment_value, is_deleted, row_hash,
                created_step_id, updated_step_id, created_at, updated_at)
            SELECT
                t.order_id, t.payment_sequential, t.customer_sk, t.purchase_date_key,
                t.payment_type, t.payment_installments, t.payment_value, t.is_deleted, t.row_hash,
                v_step_id, v_step_id, v_loaded_at, v_loaded_at
            FROM tmp_fact_payment t
            WHERE t.rule_code IS NULL
            ON CONFLICT (order_id, payment_sequential) DO UPDATE
               SET purchase_date_key = EXCLUDED.purchase_date_key,
                   payment_type = EXCLUDED.payment_type,
                   payment_installments = EXCLUDED.payment_installments,
                   payment_value = EXCLUDED.payment_value,
                   is_deleted = EXCLUDED.is_deleted,
                   row_hash = EXCLUDED.row_hash,
                   updated_step_id = EXCLUDED.updated_step_id,
                   updated_at = EXCLUDED.updated_at
             WHERE dds.fact_payment.row_hash <> EXCLUDED.row_hash
            RETURNING (xmax = 0) AS inserted
        )
        SELECT count(*) FILTER (WHERE inserted),
               count(*) FILTER (WHERE NOT inserted)
          INTO v_ins, v_upd
          FROM up;

        SELECT count(*) INTO v_miss
          FROM tmp_fact_payment t
         WHERE t.rule_code IS NULL
           AND NOT EXISTS (SELECT 1 FROM dds.fact_payment f
                            WHERE f.order_id = t.order_id
                              AND f.payment_sequential = t.payment_sequential);
        IF v_miss > 0 THEN
            RAISE EXCEPTION 'нарушен инвариант: в таблице fact_payment отсутствуют строки-источники (%)', v_miss;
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
        RAISE EXCEPTION 'load_dds_fact_payment провален: %', v_error;
    END IF;
END
$$;
