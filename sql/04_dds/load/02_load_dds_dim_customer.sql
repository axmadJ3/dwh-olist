CREATE OR REPLACE PROCEDURE etl.load_dds_dim_customer(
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
    v_error text;
BEGIN
    IF v_run_id IS NULL THEN
        INSERT INTO audit.run (batch_name) VALUES (p_batch)
        RETURNING run_id INTO v_run_id;
        v_own_run := true;
    END IF;

    INSERT INTO audit.run_step (run_id, stage, table_name)
    VALUES (v_run_id, 'load_dds', 'dim_customer')
    RETURNING step_id INTO v_step_id;

    SELECT started_at INTO v_loaded_at FROM audit.run WHERE run_id = v_run_id;
    COMMIT;

    BEGIN
        PERFORM etl.assert_prev_stage('load_ods', 'customers', p_batch, v_run_id);

        SELECT count(*) INTO v_read FROM ods.ods_customer;

        WITH up AS (
            INSERT INTO dds.dim_customer (
                customer_id, customer_unique_id, customer_zip_code_prefix,
                customer_city, customer_state, is_deleted, row_hash,
                created_step_id, updated_step_id, created_at, updated_at)
            SELECT
                oc.customer_id,
                oc.customer_unique_id,
                oc.customer_zip_code_prefix,
                oc.customer_city,
                oc.customer_state,
                oc.is_deleted,
                md5(concat_ws('|',
                    coalesce(oc.customer_unique_id::text, '~'),
                    coalesce(oc.customer_zip_code_prefix::text, '~'),
                    coalesce(oc.customer_city, '~'),
                    coalesce(oc.customer_state::text, '~'),
                    oc.is_deleted::text)),
                v_step_id, v_step_id, v_loaded_at, v_loaded_at
            FROM ods.ods_customer oc
            ON CONFLICT (customer_id) DO UPDATE
               SET customer_unique_id = EXCLUDED.customer_unique_id,
                   customer_zip_code_prefix = EXCLUDED.customer_zip_code_prefix,
                   customer_city = EXCLUDED.customer_city,
                   customer_state = EXCLUDED.customer_state,
                   is_deleted = EXCLUDED.is_deleted,
                   row_hash = EXCLUDED.row_hash,
                   updated_step_id = EXCLUDED.updated_step_id,
                   updated_at = EXCLUDED.updated_at
             WHERE dds.dim_customer.row_hash <> EXCLUDED.row_hash
            RETURNING (xmax = 0) AS inserted
        )
        SELECT count(*) FILTER (WHERE inserted),
               count(*) FILTER (WHERE NOT inserted)
          INTO v_ins, v_upd
          FROM up;

        IF (SELECT count(*) FROM dds.dim_customer) < v_read THEN
            RAISE EXCEPTION 'нарушен инвариант: в dim_customer меньше строк, чем в ods (%)', v_read;
        END IF;

    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
        v_read := 0; v_ins := 0; v_upd := 0;
    END;

    UPDATE audit.run_step
       SET status = CASE WHEN v_error IS NULL THEN 'success' ELSE 'failed' END,
           rows_read = v_read, rows_inserted = v_ins, rows_updated = v_upd, rows_rejected = 0,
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
        RAISE EXCEPTION 'load_dds_dim_customer провален: %', v_error;
    END IF;
END
$$;
