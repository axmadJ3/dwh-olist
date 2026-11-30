CREATE OR REPLACE PROCEDURE etl.run_dds(p_batch text, p_run_id int DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_run_id int := p_run_id;
    v_own boolean := (p_run_id IS NULL);
    v_status text;
    v_ok boolean := true;
BEGIN
    IF v_own THEN
        INSERT INTO audit.run (batch_name) VALUES (p_batch)
        RETURNING run_id INTO v_run_id;
        COMMIT;
    END IF;

    IF v_ok THEN CALL etl.load_dds_dim_date(p_batch, v_run_id);
                 v_ok := etl.count_failed(v_run_id, 'load_dds') = 0; END IF;
    IF v_ok THEN CALL etl.load_dds_dim_customer(p_batch, v_run_id);
                 v_ok := etl.count_failed(v_run_id, 'load_dds') = 0; END IF;
    IF v_ok THEN CALL etl.load_dds_dim_seller(p_batch, v_run_id);
                 v_ok := etl.count_failed(v_run_id, 'load_dds') = 0; END IF;
    IF v_ok THEN CALL etl.load_dds_dim_product_scd2(p_batch, v_run_id);
                 v_ok := etl.count_failed(v_run_id, 'load_dds') = 0; END IF;
    IF v_ok THEN CALL etl.load_dds_fact_order_item(p_batch, v_run_id);
                 v_ok := etl.count_failed(v_run_id, 'load_dds') = 0; END IF;
    IF v_ok THEN CALL etl.load_dds_fact_payment(p_batch, v_run_id);
                 v_ok := etl.count_failed(v_run_id, 'load_dds') = 0; END IF;

    IF v_own THEN
        UPDATE audit.run
           SET status = CASE WHEN EXISTS (SELECT 1 FROM audit.run_step
                                           WHERE run_id = v_run_id AND status <> 'success')
                             THEN 'failed' ELSE 'success' END,
               finished_at = clock_timestamp()
         WHERE run_id = v_run_id
        RETURNING status INTO v_status;
        COMMIT;
        IF v_status <> 'success' THEN
            RAISE EXCEPTION 'run_dds: run % failed, see audit.run_step', v_run_id;
        END IF;
    END IF;
END
$$;
