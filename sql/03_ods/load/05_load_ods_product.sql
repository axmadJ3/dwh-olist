CREATE OR REPLACE PROCEDURE etl.load_ods_product(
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
    VALUES (v_run_id, 'load_ods', 'products')
    RETURNING step_id INTO v_step_id;

    SELECT started_at INTO v_loaded_at FROM audit.run WHERE run_id = v_run_id;
    COMMIT;

    BEGIN
        v_stg_step := etl.assert_prev_stage('load_stg', 'products', p_batch, v_run_id);

        SELECT count(*) INTO v_read FROM staging.products;
        SELECT count(*) INTO v_active FROM ods.ods_product WHERE NOT is_deleted;
        IF v_read = 0 OR v_read < v_active * c_min_ratio THEN
            RAISE EXCEPTION
                'снимок выглядит сломанным: в промежуточном состоянии есть % строк, в ods — % активных строк', v_read, v_active;
        END IF;

        UPDATE ods.ods_product op
            SET product_category_name = sp.product_category_name,
                product_name_length = sp.product_name_length,
                product_description_length = sp.product_description_length,
                product_photos_qty = sp.product_photos_qty,
                product_weight_g = sp.product_weight_g,
                product_length_cm = sp.product_length_cm,
                product_height_cm = sp.product_height_cm,
                product_width_cm = sp.product_width_cm,
                row_hash = sp.row_hash,
                updated_step_id = v_step_id,
                updated_at = v_loaded_at,
                is_deleted = false,
                deleted_at = NULL
            FROM staging.products sp
            WHERE op.product_id = sp.product_id
                AND (op.row_hash <> sp.row_hash OR op.is_deleted);
        GET DIAGNOSTICS v_upd = ROW_COUNT;

        INSERT INTO ods.ods_product (
            product_id,
            product_category_name,
            product_name_length,
            product_description_length,
            product_photos_qty,
            product_weight_g,
            product_length_cm,
            product_height_cm,
            product_width_cm,
            row_hash,
            created_step_id,
            updated_step_id,
            created_at,
            updated_at)
        SELECT
            sp.product_id,
            sp.product_category_name,
            sp.product_name_length,
            sp.product_description_length,
            sp.product_photos_qty,
            sp.product_weight_g,
            sp.product_length_cm,
            sp.product_height_cm,
            sp.product_width_cm,
            sp.row_hash,
            v_step_id,
            v_step_id,
            v_loaded_at,
            v_loaded_at
        FROM staging.products sp
        WHERE NOT EXISTS (SELECT 1 FROM ods.ods_product op WHERE op.product_id = sp.product_id);
        GET DIAGNOSTICS v_ins = ROW_COUNT;

        UPDATE ods.ods_product op
            SET is_deleted = true,
                deleted_at = v_loaded_at,
                updated_step_id = v_step_id,
                updated_at = v_loaded_at
            WHERE NOT op.is_deleted
                AND NOT EXISTS (SELECT 1 FROM staging.products sp
                                WHERE sp.product_id = op.product_id)
                AND NOT EXISTS (SELECT 1 FROM audit.reject r
                                WHERE r.step_id = v_stg_step
                                    AND r.business_key = replace(op.product_id::text, '-', ''));
        GET DIAGNOSTICS v_del = ROW_COUNT;

        SELECT count(*) INTO v_active FROM ods.ods_product WHERE NOT is_deleted;
        SELECT count(*) INTO v_held
        FROM ods.ods_product op
        WHERE NOT op.is_deleted
            AND NOT EXISTS (SELECT 1 FROM staging.products sp
                           WHERE sp.product_id = op.product_id);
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
        RAISE EXCEPTION 'load_ods_product провален: %', v_error;
    END IF;
END
$$;
