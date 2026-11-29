CREATE OR REPLACE PROCEDURE etl.run_all(
    p_batch text,
    p_from text DEFAULT 'raw',
    p_to text DEFAULT 'dds'
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_stages text[] := ARRAY['raw','stg','ods','dds'];
    v_from int := array_position(v_stages, lower(p_from));
    v_to int := array_position(v_stages, lower(p_to));
    v_run_id int;
    v_i int;
    v_stage text;
    v_status text;
BEGIN
    IF v_from IS NULL OR v_to IS NULL OR v_from > v_to THEN
        RAISE EXCEPTION 'неудачный диапазон этапов: % .. % (разрешённый порядок: %)', p_from, p_to, v_stages;
    END IF;

    INSERT INTO audit.run (batch_name) VALUES (p_batch)
    RETURNING run_id INTO v_run_id;
    COMMIT;

    FOR v_i IN v_from .. v_to LOOP
        v_stage := v_stages[v_i];
        CASE v_stage
            WHEN 'raw' THEN CALL etl.run_raw(p_batch, v_run_id);
            WHEN 'stg' THEN CALL etl.run_stg(p_batch, v_run_id);
            WHEN 'ods' THEN CALL etl.run_ods(p_batch, v_run_id);
            WHEN 'dds' THEN CALL etl.run_dds(p_batch, v_run_id);
        END CASE;

        EXIT WHEN etl.count_failed(v_run_id,  'load_' || v_stage END) > 0;
    END LOOP;

    UPDATE audit.run
       SET status = CASE WHEN EXISTS (SELECT 1 FROM audit.run_step
                                       WHERE run_id = v_run_id AND status <> 'success')
                        THEN 'failed' ELSE 'success' END,
            finished_at = clock_timestamp()
        WHERE run_id = v_run_id
    RETURNING status INTO v_status;
    COMMIT;

    IF v_status <> 'success' THEN
        RAISE EXCEPTION 'запуск % провален, смотри audit.run_step', v_run_id;
    END IF;
END
$$;

CALL etl.run_all('batch_004');
