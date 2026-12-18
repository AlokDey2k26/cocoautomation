-- ============================================================================
-- STEP 08: Hardened Schema Drift Detection & Propagation Procedures (V2)
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

CREATE OR REPLACE PROCEDURE COCO_DB.OPENFLOW_CTL.SP_SYNC_SCHEMA_DRIFT(
  SRC_TABLE VARCHAR,
  TGT_TABLE VARCHAR
)
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
  invalid_identifier_ex EXCEPTION (-20001, 'Invalid SQL identifier supplied to SP_SYNC_SCHEMA_DRIFT');
  unregistered_table_ex EXCEPTION (-20002, 'Table pair is not an active registered physical pipeline');

  v_start_ts       TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
  v_src_upper      VARCHAR;
  v_tgt_upper      VARCHAR;
  v_quoted_tgt     VARCHAR;
  v_allowed_cnt    NUMBER DEFAULT 0;

  rs_add           RESULTSET;
  rs_drop          RESULTSET;
  rs_type          RESULTSET;
  rs_alerts        RESULTSET;

  v_col            VARCHAR;
  v_quoted_col     VARCHAR;
  v_full_type      VARCHAR;
  v_old_type       VARCHAR;
  v_new_type       VARCHAR;
  v_alter_sql      VARCHAR;

  v_added          NUMBER DEFAULT 0;
  v_dropped        NUMBER DEFAULT 0;
  v_type_changed   NUMBER DEFAULT 0;
  v_total_events   NUMBER DEFAULT 0;

  v_drift_summary  VARCHAR DEFAULT '';
  v_ddl_hash       VARCHAR;
  v_channel_type   VARCHAR;
  v_notif_int      VARCHAR;
  v_recipient      VARCHAR;
  v_subject        VARCHAR;
  v_email_body     VARCHAR;
  v_err_msg        VARCHAR;
  v_diag_msg       VARCHAR;
BEGIN
  -- 1. Strict identifier regex validation (SQLi defense layer 1)
  IF (
    :SRC_TABLE IS NULL
    OR :TGT_TABLE IS NULL
    OR NOT REGEXP_LIKE(:SRC_TABLE, '^[A-Za-z_][A-Za-z0-9_]{0,127}$')
    OR NOT REGEXP_LIKE(:TGT_TABLE, '^[A-Za-z_][A-Za-z0-9_]{0,127}$')
  ) THEN
    RAISE invalid_identifier_ex;
  END IF;

  v_src_upper := UPPER(:SRC_TABLE);
  v_tgt_upper := UPPER(:TGT_TABLE);

  -- 2. Registry allowlist validation (SQLi defense layer 2)
  SELECT COUNT(*)
  INTO :v_allowed_cnt
  FROM COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  WHERE source_schema = 'SOURCE_ERP'
    AND UPPER(source_table_name) = :v_src_upper
    AND target_schema = 'TARGET_MART'
    AND UPPER(target_table_name) = :v_tgt_upper
    AND is_active = TRUE
    AND load_strategy IN ('SCD2_STREAM', 'FACT_MERGE');

  IF (v_allowed_cnt = 0) THEN
    RAISE unregistered_table_ex;
  END IF;

  -- Double-quoted identifier escaping (SQLi defense layer 3)
  v_quoted_tgt := '"' || REPLACE(:v_tgt_upper, '"', '""') || '"';

  -- 3. ADD_COLUMN: Detect new source columns and propagate with full precision/scale/length
  rs_add := (
    SELECT
      s.COLUMN_NAME,
      CASE
        WHEN s.DATA_TYPE IN ('NUMBER', 'DECIMAL', 'NUMERIC')
          THEN 'NUMBER(' || COALESCE(s.NUMERIC_PRECISION, 38)::VARCHAR || ',' || COALESCE(s.NUMERIC_SCALE, 0)::VARCHAR || ')'
        WHEN s.DATA_TYPE IN ('TEXT', 'VARCHAR')
          THEN 'VARCHAR(' || COALESCE(s.CHARACTER_MAXIMUM_LENGTH, 16777216)::VARCHAR || ')'
        WHEN s.DATA_TYPE LIKE 'TIMESTAMP%' AND s.DATETIME_PRECISION IS NOT NULL
          THEN s.DATA_TYPE || '(' || s.DATETIME_PRECISION::VARCHAR || ')'
        ELSE s.DATA_TYPE
      END AS FULL_TYPE
    FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS AS s
    WHERE s.TABLE_SCHEMA = 'SOURCE_ERP'
      AND s.TABLE_NAME = :v_src_upper
      AND NOT EXISTS (
        SELECT 1
        FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS AS t
        WHERE t.TABLE_SCHEMA = 'TARGET_MART'
          AND t.TABLE_NAME = :v_tgt_upper
          AND t.COLUMN_NAME = s.COLUMN_NAME
      )
    ORDER BY s.ORDINAL_POSITION
  );

  LET cur_add CURSOR FOR rs_add;
  FOR rec IN cur_add DO
    v_col := rec.COLUMN_NAME;
    v_full_type := rec.FULL_TYPE;

    IF (NOT REGEXP_LIKE(:v_col, '^[A-Za-z_][A-Za-z0-9_]{0,127}$')) THEN
      RAISE invalid_identifier_ex;
    END IF;

    v_quoted_col := '"' || REPLACE(:v_col, '"', '""') || '"';
    v_alter_sql := 'ALTER TABLE "COCO_DB"."TARGET_MART".' || :v_quoted_tgt || ' ADD COLUMN ' || :v_quoted_col || ' ' || :v_full_type;
    EXECUTE IMMEDIATE :v_alter_sql;

    INSERT INTO COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG (
      source_table_name,
      target_table_name,
      change_type,
      column_name,
      old_col_definition,
      new_col_definition,
      action_taken
    )
    VALUES (
      :v_src_upper,
      :v_tgt_upper,
      'ADD_COLUMN',
      :v_col,
      NULL,
      :v_col || ' ' || :v_full_type,
      'AUTO_ADDED'
    );

    v_drift_summary := v_drift_summary || '\n  - [ADD_COLUMN / AUTO_ADDED] ' || v_col || ' ' || v_full_type;
    v_added := v_added + 1;
  END FOR;

  -- 4. DROP_COLUMN_ALERT: Detect columns removed from source (alert only, never drop data)
  rs_drop := (
    SELECT
      t.COLUMN_NAME,
      CASE
        WHEN t.DATA_TYPE IN ('NUMBER', 'DECIMAL', 'NUMERIC')
          THEN 'NUMBER(' || COALESCE(t.NUMERIC_PRECISION, 38)::VARCHAR || ',' || COALESCE(t.NUMERIC_SCALE, 0)::VARCHAR || ')'
        WHEN t.DATA_TYPE IN ('TEXT', 'VARCHAR')
          THEN 'VARCHAR(' || COALESCE(t.CHARACTER_MAXIMUM_LENGTH, 16777216)::VARCHAR || ')'
        WHEN t.DATA_TYPE LIKE 'TIMESTAMP%' AND t.DATETIME_PRECISION IS NOT NULL
          THEN t.DATA_TYPE || '(' || t.DATETIME_PRECISION::VARCHAR || ')'
        ELSE t.DATA_TYPE
      END AS OLD_TYPE
    FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS AS t
    WHERE t.TABLE_SCHEMA = 'TARGET_MART'
      AND t.TABLE_NAME = :v_tgt_upper
      AND t.COLUMN_NAME NOT IN (
        'CUSTOMER_SK', 'EFFECTIVE_FROM', 'EFFECTIVE_TO',
        'IS_CURRENT', 'IS_DELETED', 'ROW_HASH', 'LOADED_AT'
      )
      AND NOT EXISTS (
        SELECT 1
        FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS AS s
        WHERE s.TABLE_SCHEMA = 'SOURCE_ERP'
          AND s.TABLE_NAME = :v_src_upper
          AND s.COLUMN_NAME = t.COLUMN_NAME
      )
    ORDER BY t.ORDINAL_POSITION
  );

  LET cur_drop CURSOR FOR rs_drop;
  FOR rec IN cur_drop DO
    v_col := rec.COLUMN_NAME;
    v_old_type := rec.OLD_TYPE;

    INSERT INTO COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG (
      source_table_name,
      target_table_name,
      change_type,
      column_name,
      old_col_definition,
      new_col_definition,
      action_taken
    )
    VALUES (
      :v_src_upper,
      :v_tgt_upper,
      'DROP_COLUMN_ALERT',
      :v_col,
      :v_col || ' ' || :v_old_type,
      NULL,
      'ALERT_ONLY'
    );

    v_drift_summary := v_drift_summary || '\n  - [DROP_COLUMN_ALERT / ALERT_ONLY] ' || v_col || ' ' || v_old_type;
    v_dropped := v_dropped + 1;
  END FOR;

  -- 5. TYPE_CHANGE_ALERT: Detect precision/scale/length/type changes between source and target
  rs_type := (
    WITH src_cols AS (
      SELECT
        COLUMN_NAME,
        CASE
          WHEN DATA_TYPE IN ('NUMBER', 'DECIMAL', 'NUMERIC')
            THEN 'NUMBER(' || COALESCE(NUMERIC_PRECISION, 38)::VARCHAR || ',' || COALESCE(NUMERIC_SCALE, 0)::VARCHAR || ')'
          WHEN DATA_TYPE IN ('TEXT', 'VARCHAR')
            THEN 'VARCHAR(' || COALESCE(CHARACTER_MAXIMUM_LENGTH, 16777216)::VARCHAR || ')'
          WHEN DATA_TYPE LIKE 'TIMESTAMP%' AND DATETIME_PRECISION IS NOT NULL
            THEN DATA_TYPE || '(' || DATETIME_PRECISION::VARCHAR || ')'
          ELSE DATA_TYPE
        END AS FULL_TYPE
      FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS
      WHERE TABLE_SCHEMA = 'SOURCE_ERP'
        AND TABLE_NAME = :v_src_upper
    ),
    tgt_cols AS (
      SELECT
        COLUMN_NAME,
        CASE
          WHEN DATA_TYPE IN ('NUMBER', 'DECIMAL', 'NUMERIC')
            THEN 'NUMBER(' || COALESCE(NUMERIC_PRECISION, 38)::VARCHAR || ',' || COALESCE(NUMERIC_SCALE, 0)::VARCHAR || ')'
          WHEN DATA_TYPE IN ('TEXT', 'VARCHAR')
            THEN 'VARCHAR(' || COALESCE(CHARACTER_MAXIMUM_LENGTH, 16777216)::VARCHAR || ')'
          WHEN DATA_TYPE LIKE 'TIMESTAMP%' AND DATETIME_PRECISION IS NOT NULL
            THEN DATA_TYPE || '(' || DATETIME_PRECISION::VARCHAR || ')'
          ELSE DATA_TYPE
        END AS FULL_TYPE
      FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS
      WHERE TABLE_SCHEMA = 'TARGET_MART'
        AND TABLE_NAME = :v_tgt_upper
    )
    SELECT
      s.COLUMN_NAME,
      t.FULL_TYPE AS OLD_TYPE,
      s.FULL_TYPE AS NEW_TYPE
    FROM src_cols AS s
    INNER JOIN tgt_cols AS t
      ON s.COLUMN_NAME = t.COLUMN_NAME
    WHERE s.FULL_TYPE <> t.FULL_TYPE
    ORDER BY s.COLUMN_NAME
  );

  LET cur_type CURSOR FOR rs_type;
  FOR rec IN cur_type DO
    v_col := rec.COLUMN_NAME;
    v_old_type := rec.OLD_TYPE;
    v_new_type := rec.NEW_TYPE;

    INSERT INTO COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG (
      source_table_name,
      target_table_name,
      change_type,
      column_name,
      old_col_definition,
      new_col_definition,
      action_taken
    )
    VALUES (
      :v_src_upper,
      :v_tgt_upper,
      'TYPE_CHANGE_ALERT',
      :v_col,
      :v_col || ' ' || :v_old_type,
      :v_col || ' ' || :v_new_type,
      'ALERT_ONLY'
    );

    v_drift_summary := v_drift_summary || '\n  - [TYPE_CHANGE_ALERT / ALERT_ONLY] ' || v_col || ': ' || v_old_type || ' -> ' || v_new_type;
    v_type_changed := v_type_changed + 1;
  END FOR;

  -- 6. Compute source schema SHA-256 hash and update PIPELINE_TABLE_REGISTRY
  SELECT SHA2(
    LISTAGG(
      COLUMN_NAME || ':' ||
      CASE
        WHEN DATA_TYPE IN ('NUMBER', 'DECIMAL', 'NUMERIC')
          THEN 'NUMBER(' || COALESCE(NUMERIC_PRECISION, 38)::VARCHAR || ',' || COALESCE(NUMERIC_SCALE, 0)::VARCHAR || ')'
        WHEN DATA_TYPE IN ('TEXT', 'VARCHAR')
          THEN 'VARCHAR(' || COALESCE(CHARACTER_MAXIMUM_LENGTH, 16777216)::VARCHAR || ')'
        WHEN DATA_TYPE LIKE 'TIMESTAMP%' AND DATETIME_PRECISION IS NOT NULL
          THEN DATA_TYPE || '(' || DATETIME_PRECISION::VARCHAR || ')'
        ELSE DATA_TYPE
      END,
      '|'
    ) WITHIN GROUP (ORDER BY ORDINAL_POSITION),
    256
  )
  INTO :v_ddl_hash
  FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS
  WHERE TABLE_SCHEMA = 'SOURCE_ERP'
    AND TABLE_NAME = :v_src_upper;

  UPDATE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  SET last_ddl_sync_ts = CURRENT_TIMESTAMP(),
      ddl_sync_hash = :v_ddl_hash
  WHERE source_schema = 'SOURCE_ERP'
    AND UPPER(source_table_name) = :v_src_upper
    AND target_schema = 'TARGET_MART'
    AND UPPER(target_table_name) = :v_tgt_upper;

  -- 7. Externalized alert notification via OPENFLOW_CTL.ALERT_CONFIG (EMAIL + WEBHOOK, non-blocking)
  v_total_events := v_added + v_dropped + v_type_changed;
  IF (v_total_events > 0) THEN
    v_subject := 'COCO_DB Schema Drift: ' || v_total_events || ' change(s) on ' || v_tgt_upper;
    v_email_body := 'Schema drift detected on SOURCE_ERP.' || v_src_upper ||
                    ' -> TARGET_MART.' || v_tgt_upper || ':' ||
                    v_drift_summary ||
                    '\n\nDDL Hash: ' || COALESCE(v_ddl_hash, 'N/A') ||
                    '\nDetected at: ' || CURRENT_TIMESTAMP()::VARCHAR;

    rs_alerts := (
      SELECT channel_type, notification_integration, recipient_target
      FROM COCO_DB.OPENFLOW_CTL.ALERT_CONFIG
      WHERE alert_category = 'SCHEMA_DRIFT'
        AND channel_type IN ('EMAIL', 'WEBHOOK')
        AND is_enabled = TRUE
    );

    LET cur_alerts CURSOR FOR rs_alerts;
    FOR alert_rec IN cur_alerts DO
      v_channel_type := UPPER(alert_rec.channel_type);
      v_notif_int := alert_rec.notification_integration;
      v_recipient := alert_rec.recipient_target;
      BEGIN
        IF (v_channel_type = 'EMAIL') THEN
          CALL SYSTEM$SEND_EMAIL(:v_notif_int, :v_recipient, :v_subject, :v_email_body);
        ELSEIF (v_channel_type = 'WEBHOOK') THEN
          CALL SYSTEM$SEND_SNOWFLAKE_NOTIFICATION(
            SNOWFLAKE.NOTIFICATION.TEXT_PLAIN(:v_email_body),
            SNOWFLAKE.NOTIFICATION.INTEGRATION(:v_notif_int)
          );
        END IF;
      EXCEPTION
        WHEN OTHER THEN
          NULL;
      END;
    END FOR;
  END IF;

  -- 8. Record telemetry in PIPELINE_RUN_AUDIT
  INSERT INTO COCO_DB.OPENFLOW_CTL.PIPELINE_RUN_AUDIT (
    task_name,
    procedure_name,
    start_ts,
    end_ts,
    status,
    rows_processed,
    status_details
  )
  VALUES (
    'TSK_ROOT_DRIFT_CHECK',
    'SP_SYNC_SCHEMA_DRIFT',
    :v_start_ts,
    CURRENT_TIMESTAMP(),
    'SUCCESS',
    :v_total_events,
    'Drift sync ' || :v_src_upper || ' -> ' || :v_tgt_upper ||
    ' | added=' || :v_added || ', drop_alerts=' || :v_dropped || ', type_alerts=' || :v_type_changed
  );

  RETURN 'Schema drift check complete for ' || v_src_upper || ' -> ' || v_tgt_upper ||
         '. Added: ' || v_added || ', Drop alerts: ' || v_dropped || ', Type alerts: ' || v_type_changed;

EXCEPTION
  WHEN OTHER THEN
    v_err_msg := 'SQLCODE=' || SQLCODE || ' (SQLSTATE=' || SQLSTATE || '); inspect AI_OPS.COCO_EVENT_TABLE for diagnostics';
    v_diag_msg := 'SP_SYNC_SCHEMA_DRIFT failed | SQLCODE=' || SQLCODE || ' | SQLSTATE=' || SQLSTATE;
    BEGIN
      CALL SYSTEM$LOG_ERROR(:v_diag_msg);
    EXCEPTION
      WHEN OTHER THEN
        NULL;
    END;
    INSERT INTO COCO_DB.OPENFLOW_CTL.PIPELINE_RUN_AUDIT (
      task_name,
      procedure_name,
      start_ts,
      end_ts,
      status,
      rows_processed,
      status_details
    )
    VALUES (
      'TSK_ROOT_DRIFT_CHECK',
      'SP_SYNC_SCHEMA_DRIFT',
      :v_start_ts,
      CURRENT_TIMESTAMP(),
      'FAILED',
      0,
      :v_err_msg
    );
    RAISE;
END;
$$;

-- Orchestrator wrapper invoked by TSK_ROOT_DRIFT_CHECK
CREATE OR REPLACE PROCEDURE COCO_DB.OPENFLOW_CTL.SP_SYNC_ALL_REGISTERED_DRIFT()
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
  v_start_ts   TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
  v_checked    NUMBER DEFAULT 0;
  v_src_tbl    VARCHAR;
  v_tgt_tbl    VARCHAR;
  v_err_msg    VARCHAR;
  v_diag_msg   VARCHAR;
  rs_pipelines RESULTSET;
BEGIN
  rs_pipelines := (
    SELECT source_table_name, target_table_name
    FROM COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
    WHERE is_active = TRUE
      AND load_strategy IN ('SCD2_STREAM', 'FACT_MERGE')
    ORDER BY source_table_name, target_table_name
  );

  LET cur_pipe CURSOR FOR rs_pipelines;
  FOR rec IN cur_pipe DO
    v_src_tbl := rec.source_table_name;
    v_tgt_tbl := rec.target_table_name;
    CALL COCO_DB.OPENFLOW_CTL.SP_SYNC_SCHEMA_DRIFT(:v_src_tbl, :v_tgt_tbl);
    v_checked := v_checked + 1;
  END FOR;

  RETURN 'Registered drift sync complete. Pipelines checked: ' || v_checked;

EXCEPTION
  WHEN OTHER THEN
    v_err_msg := 'SQLCODE=' || SQLCODE || ' (SQLSTATE=' || SQLSTATE || '); inspect AI_OPS.COCO_EVENT_TABLE for diagnostics';
    v_diag_msg := 'SP_SYNC_ALL_REGISTERED_DRIFT failed | SQLCODE=' || SQLCODE || ' | SQLSTATE=' || SQLSTATE;
    BEGIN
      CALL SYSTEM$LOG_ERROR(:v_diag_msg);
    EXCEPTION
      WHEN OTHER THEN
        NULL;
    END;
    INSERT INTO COCO_DB.OPENFLOW_CTL.PIPELINE_RUN_AUDIT (
      task_name,
      procedure_name,
      start_ts,
      end_ts,
      status,
      rows_processed,
      status_details
    )
    VALUES (
      'TSK_ROOT_DRIFT_CHECK',
      'SP_SYNC_ALL_REGISTERED_DRIFT',
      :v_start_ts,
      CURRENT_TIMESTAMP(),
      'FAILED',
      0,
      :v_err_msg
    );
    RAISE;
END;
$$;
