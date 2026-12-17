-- ============================================================================
-- STEP 08: Schema Drift Detection & Propagation Procedure
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

CREATE OR REPLACE PROCEDURE SP_SYNC_SCHEMA_DRIFT(SRC_TABLE VARCHAR, TGT_TABLE VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
  rs RESULTSET;
  v_col VARCHAR;
  v_type VARCHAR;
  v_alter_sql VARCHAR;
  v_changes NUMBER DEFAULT 0;
  v_added_cols VARCHAR DEFAULT '';
  v_email_body VARCHAR;
  v_subject VARCHAR;
BEGIN
  -- Parameters bind inside the body, not in a DECLARE-time cursor
  rs := (
    SELECT s.COLUMN_NAME, s.DATA_TYPE
    FROM INFORMATION_SCHEMA.COLUMNS s
    WHERE s.TABLE_SCHEMA = 'SOURCE_ERP'
      AND s.TABLE_NAME = UPPER(:SRC_TABLE)
      AND NOT EXISTS (
        SELECT 1 FROM INFORMATION_SCHEMA.COLUMNS t
        WHERE t.TABLE_SCHEMA = 'TARGET_MART'
          AND t.TABLE_NAME = UPPER(:TGT_TABLE)
          AND t.COLUMN_NAME = s.COLUMN_NAME
      )
  );
  LET col_rec CURSOR FOR rs;
  FOR rec IN col_rec DO
    v_col := rec.COLUMN_NAME;
    v_type := rec.DATA_TYPE;
    v_alter_sql := 'ALTER TABLE COCO_DB.TARGET_MART.' || :TGT_TABLE || ' ADD COLUMN ' || v_col || ' ' || v_type;
    EXECUTE IMMEDIATE :v_alter_sql;

    INSERT INTO OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG (target_table_name, change_type, old_col_definition, new_col_definition)
    VALUES (:TGT_TABLE, 'ADD_COLUMN', NULL, :v_col || ' ' || :v_type);

    v_added_cols := v_added_cols || '\n  - ' || v_col || ' ' || v_type;
    v_changes := v_changes + 1;
  END FOR;

  -- Real-time drift alert via COCO_EMAIL_INT (step_02)
  IF (v_changes > 0) THEN
    v_email_body := 'Schema drift detected on SOURCE_ERP.' || UPPER(:SRC_TABLE) ||
                    '. Columns propagated to TARGET_MART.' || UPPER(:TGT_TABLE) || ':' ||
                    v_added_cols || '\n\nDetected at: ' || CURRENT_TIMESTAMP()::VARCHAR;
    v_subject := 'COCO_DB schema drift: ' || v_changes || ' new column(s) on ' || UPPER(:TGT_TABLE);
    CALL SYSTEM$SEND_EMAIL('COCO_EMAIL_INT', 'alokdey2k26@gmail.com', :v_subject, :v_email_body);
  END IF;

  RETURN 'Schema drift check complete. Columns added: ' || v_changes;
END;
$$;
