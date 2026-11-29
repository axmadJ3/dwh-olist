CREATE OR REPLACE PROCEDURE etl.load_ods_order_payment(
    p_batch  text,
    p_run_id int DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    c_min_ratio constant numeric := 0.5;
    v_run_id int := p_run_id;
    v_own_run boolean := false;
    v_step_id int;
    v_stg_step int;
    v_loaded_at timestamptz;
    v_read int := 0;
    v_ins int := 0;
    v_upd int := 0;
    v_del int := 0;
    v_active int := 0;
    v_held int := 0;
    v_error text;
BEGIN
    IF v_run_id IS NULL THEN
        INSERT INTO audit.run (batch_name) VALUES (p_batch)
        RETURNING run_id INTO v_run_id;
        v_own_run := true;
    END IF;

    INSERT INTO audit.run_step (run_id, stage, table_name)
    VALUES (v_run_id, 'load_ods', 'order_payments')
    RETURNING step_id INTO v_step_id;

    SELECT started_at INTO v_loaded_at FROM audit.run WHERE run_id = v_run_id;
    COMMIT;

    BEGIN
        v_stg_step := etl.assert_prev_stage('load_stg', 'order_payments', p_batch, v_run_id);

        SELECT count(*) INTO v_read FROM staging.order_payments;
        SELECT count(*) INTO v_active FROM ods.ods_order_payment WHERE NOT is_deleted;
        IF v_read = 0 OR v_read < v_active * c_min_ratio THEN
            RAISE EXCEPTION
                'снимок выглядит сломанным: в промежуточном состоянии есть % строк, в ods — % активных строк', v_read, v_active;
        END IF;

        UPDATE ods.ods_order_payment oop
            SET payment_type = sop.payment_type,
                payment_installments = sop.payment_installments,
                payment_value = sop.payment_value,
                row_hash = sop.row_hash,
                updated_step_id = v_step_id,
                updated_at = v_loaded_at,
                is_deleted = false,
                deleted_at = NULL
            FROM staging.order_payments sop
            WHERE oop.order_id = sop.order_id
                AND oop.payment_sequential = sop.payment_sequential
                AND (oop.row_hash <> sop.row_hash OR oop.is_deleted);
        GET DIAGNOSTICS v_upd = ROW_COUNT;

        INSERT INTO ods.ods_order_payment (
            order_id,
            payment_sequential,
            payment_type,
            payment_installments,
            payment_value,
            row_hash,
            created_step_id,
            updated_step_id,
            created_at,
            updated_at)
        SELECT
            sop.order_id,
            sop.payment_sequential,
            sop.payment_type,
            sop.payment_installments,
            sop.payment_value,
            sop.row_hash,
            v_step_id,
            v_step_id,
            v_loaded_at,
            v_loaded_at
        FROM staging.order_payments sop
        WHERE NOT EXISTS (SELECT 1 FROM ods.ods_order_payment oop
                          WHERE oop.order_id = sop.order_id
                              AND oop.payment_sequential = sop.payment_sequential);
        GET DIAGNOSTICS v_ins = ROW_COUNT;

        UPDATE ods.ods_order_payment oop
            SET is_deleted = true,
                deleted_at = v_loaded_at,
                updated_step_id = v_step_id,
                updated_at = v_loaded_at
            WHERE NOT oop.is_deleted
                AND NOT EXISTS (SELECT 1 FROM staging.order_payments sop
                                WHERE sop.order_id = oop.order_id
                                    AND sop.payment_sequential = oop.payment_sequential)
                AND NOT EXISTS (SELECT 1 FROM audit.reject r
                                WHERE r.step_id = v_stg_step
                                    AND r.business_key = replace(oop.order_id::text, '-', '') || oop.payment_sequential::text);
        GET DIAGNOSTICS v_del = ROW_COUNT;

        SELECT count(*) INTO v_active FROM ods.ods_order_payment WHERE NOT is_deleted;
        SELECT count(*) INTO v_held
        FROM ods.ods_order_payment oop
        WHERE NOT oop.is_deleted
            AND NOT EXISTS (SELECT 1 FROM staging.order_payments sop
                           WHERE sop.order_id = oop.order_id
                               AND sop.payment_sequential = oop.payment_sequential);
        IF v_active <> v_read + v_held THEN
            RAISE EXCEPTION 
                'нарушен инвариант: ods активен=%, staging=%, удерживается из-за quarantine=%', v_active, v_read, v_held;
        END IF;

    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
        v_read := 0; v_ins := 0; v_upd := 0; v_del := 0;
    END;

    UPDATE audit.run_step
        SET status = CASE WHEN v_error IS NULL THEN 'success' ELSE 'failed' END,
            rows_read = v_read,
            rows_inserted = v_ins,
            rows_updated = v_upd + v_del,
            rows_rejected = 0,
            error_message = v_error,
            finished_at = clock_timestamp()
    WHERE step_id = v_step_id;

    IF v_own_run THEN
        UPDATE audit.run
           SET status = CASE WHEN v_error IS NULL THEN 'success' ELSE 'failed' END,
               finished_at = clock_timestamp()
         WHERE run_id = v_run_id;
    END IF;
    COMMIT;

    IF v_error IS NOT NULL AND v_own_run THEN
        RAISE EXCEPTION 'load_ods_order_payment провален: %', v_error;
    END IF;
END
$$;
