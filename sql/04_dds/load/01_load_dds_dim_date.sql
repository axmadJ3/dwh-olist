CREATE OR REPLACE PROCEDURE etl.load_dds_dim_date(
    p_batch  text,
    p_run_id int DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    c_from constant date := date '2016-01-01';
    c_to constant date := date '2020-12-31';
    v_run_id int := p_run_id;
    v_own_run boolean := false;
    v_step_id int;
    v_read int := 0;
    v_ins int := 0;
    v_error text;
BEGIN
    IF v_run_id IS NULL THEN
        INSERT INTO audit.run (batch_name) VALUES (p_batch)
        RETURNING run_id INTO v_run_id;
        v_own_run := true;
    END IF;

    INSERT INTO audit.run_step (run_id, stage, table_name)
    VALUES (v_run_id, 'load_dds', 'dim_date')
    RETURNING step_id INTO v_step_id;
    COMMIT;

    BEGIN
        v_read := (c_to - c_from) + 1;

        INSERT INTO dds.dim_date (
            date_key, full_date, calendar_year, calendar_quarter, month_no, month_name,
            day_of_month, iso_dow, day_name, iso_week, is_weekend)
        SELECT
            to_char(g.d, 'YYYYMMDD')::int,
            g.d::date,
            extract(year FROM g.d)::int,
            extract(quarter FROM g.d)::int,
            extract(month FROM g.d)::int,
            trim(to_char(g.d, 'Month')),
            extract(day FROM g.d)::int,
            extract(isodow FROM g.d)::int,
            trim(to_char(g.d, 'Day')),
            extract(week FROM g.d)::int,
            extract(isodow FROM g.d) IN (6, 7)
        FROM generate_series(c_from, c_to, interval '1 day') AS g(d)
        ON CONFLICT (date_key) DO NOTHING;
        GET DIAGNOSTICS v_ins = ROW_COUNT;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
        v_read := 0; v_ins := 0;
    END;

    UPDATE audit.run_step
       SET status = CASE WHEN v_error IS NULL THEN 'success' ELSE 'failed' END,
           rows_read = v_read, rows_inserted = v_ins, rows_updated = 0, rows_rejected = 0,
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
        RAISE EXCEPTION 'load_dds_dim_date провален: %', v_error;
    END IF;
END
$$;
