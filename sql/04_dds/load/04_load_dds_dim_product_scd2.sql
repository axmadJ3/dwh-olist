CREATE OR REPLACE PROCEDURE etl.load_dds_dim_product_scd2(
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
    v_closed int := 0;
    v_current int := 0;
    v_error text;
BEGIN
    IF v_run_id IS NULL THEN
        INSERT INTO audit.run (batch_name) VALUES (p_batch)
        RETURNING run_id INTO v_run_id;
        v_own_run := true;
    END IF;

    INSERT INTO audit.run_step (run_id, stage, table_name)
    VALUES (v_run_id, 'load_dds', 'dim_product_scd2')
    RETURNING step_id INTO v_step_id;

    SELECT started_at INTO v_loaded_at FROM audit.run WHERE run_id = v_run_id;
    COMMIT;

    BEGIN
        PERFORM etl.assert_prev_stage('load_ods', 'products', p_batch, v_run_id);
        PERFORM etl.assert_prev_stage('load_ods', 'product_category_name', p_batch, v_run_id);

        CREATE TEMPORARY TABLE tmp_dim_product ON COMMIT DROP AS
        SELECT
            p.product_id,
            p.product_category_name,
            c.product_category_name_english,
            p.product_photos_qty::int  AS product_photos_qty,
            p.product_weight_g::numeric AS product_weight_g,
            p.product_length_cm::numeric AS product_length_cm,
            p.product_height_cm::numeric AS product_height_cm,
            p.product_width_cm::numeric  AS product_width_cm,
            md5(concat_ws('|',
                coalesce(p.product_category_name, '~'),
                coalesce(c.product_category_name_english, '~'),
                coalesce(p.product_photos_qty::text, '~'),
                coalesce(p.product_weight_g::text, '~'),
                coalesce(p.product_length_cm::text, '~'),
                coalesce(p.product_height_cm::text, '~'),
                coalesce(p.product_width_cm::text, '~'))) AS row_hash
        FROM ods.ods_product p
        LEFT JOIN ods.ods_product_category_name c
               ON c.product_category_name = p.product_category_name
              AND NOT c.is_deleted
        WHERE NOT p.is_deleted;

        SELECT count(*) INTO v_read FROM tmp_dim_product;

        UPDATE dds.dim_product_scd2 d
           SET valid_to = v_loaded_at,
               is_current = false,
               closed_step_id = v_step_id
         WHERE d.is_current
           AND NOT EXISTS (SELECT 1 FROM tmp_dim_product t
                            WHERE t.product_id = d.product_id
                              AND t.row_hash   = d.row_hash);
        GET DIAGNOSTICS v_closed = ROW_COUNT;

        INSERT INTO dds.dim_product_scd2 (
            product_id, product_category_name, product_category_name_english,
            product_photos_qty, product_weight_g, product_length_cm,
            product_height_cm, product_width_cm, row_hash,
            valid_from, valid_to, is_current, created_step_id)
        SELECT
            t.product_id, t.product_category_name, t.product_category_name_english,
            t.product_photos_qty, t.product_weight_g, t.product_length_cm,
            t.product_height_cm, t.product_width_cm, t.row_hash,
            CASE WHEN EXISTS (SELECT 1 FROM dds.dim_product_scd2 h
                               WHERE h.product_id = t.product_id)
                 THEN v_loaded_at
                 ELSE timestamptz '1900-01-01 00:00:00+00'
            END,
            NULL, true, v_step_id
        FROM tmp_dim_product t
        WHERE NOT EXISTS (SELECT 1 FROM dds.dim_product_scd2 d
                           WHERE d.product_id = t.product_id AND d.is_current);
        GET DIAGNOSTICS v_ins = ROW_COUNT;

        SELECT count(*) INTO v_current FROM dds.dim_product_scd2 WHERE is_current;
        IF v_current <> v_read THEN
            RAISE EXCEPTION 'нарушен инвариант: текущие версии = %, продуктов в ods = %', v_current, v_read;
        END IF;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
        v_read := 0; v_ins := 0; v_closed := 0;
    END;

    UPDATE audit.run_step
       SET status = CASE WHEN v_error IS NULL THEN 'success' ELSE 'failed' END,
           rows_read = v_read, rows_inserted = v_ins, rows_updated = v_closed, rows_rejected = 0,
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
        RAISE EXCEPTION 'load_dds_dim_product_scd2 провален: %', v_error;
    END IF;
END
$$;

