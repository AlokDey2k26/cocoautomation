-- ============================================================================
-- STEP 09: SCD Type 2 Merge Procedure + Idempotent Initial Load (V2)
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

CREATE OR REPLACE PROCEDURE COCO_DB.OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS()
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
  invalid_column_ex EXCEPTION (-20003, 'Invalid column identifier detected in INFORMATION_SCHEMA');

  v_now           TIMESTAMP_LTZ := CURRENT_TIMESTAMP();
  v_deleted_rows  NUMBER DEFAULT 0;
  v_expired_rows  NUMBER DEFAULT 0;
  v_inserted_rows NUMBER DEFAULT 0;
  v_total_rows    NUMBER DEFAULT 0;

  rs_cols         RESULTSET;
  v_col           VARCHAR;
  v_quoted_col    VARCHAR;
  v_insert_cols   VARCHAR DEFAULT '';
  v_select_cols   VARCHAR DEFAULT '';
  v_diff_pred     VARCHAR DEFAULT '';
  v_hash_parts    VARCHAR DEFAULT '';
  v_hash_expr     VARCHAR;

  v_expire_sql    VARCHAR;
  v_insert_sql    VARCHAR;
  v_err_msg       VARCHAR;
  v_diag_msg      VARCHAR;
BEGIN
  -- Short-circuit cleanly when stream has no pending CDC records
  IF (NOT SYSTEM$STREAM_HAS_DATA('COCO_DB.SOURCE_ERP.STR_CUSTOMERS')) THEN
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
      'TSK_MERGE_DIM_CUSTOMERS',
      'SP_MERGE_DIM_CUSTOMERS',
      :v_now,
      CURRENT_TIMESTAMP(),
      'SKIPPED',
      0,
      'No pending CDC rows in SOURCE_ERP.STR_CUSTOMERS'
    );
    RETURN 'SCD2 Merge Skipped. No pending CDC rows.';
  END IF;

  -- Discover all shared non-system columns (including any drifted columns added by SP_SYNC_SCHEMA_DRIFT)
  rs_cols := (
    SELECT s.COLUMN_NAME
    FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS AS s
    INNER JOIN COCO_DB.INFORMATION_SCHEMA.COLUMNS AS t
      ON t.TABLE_SCHEMA = 'TARGET_MART'
      AND t.TABLE_NAME = 'DIM_CUSTOMERS_SCD2'
      AND t.COLUMN_NAME = s.COLUMN_NAME
    WHERE s.TABLE_SCHEMA = 'SOURCE_ERP'
      AND s.TABLE_NAME = 'CUSTOMERS'
      AND s.COLUMN_NAME NOT IN (
        'CUSTOMER_SK', 'EFFECTIVE_FROM', 'EFFECTIVE_TO',
        'IS_CURRENT', 'IS_DELETED', 'ROW_HASH'
      )
    ORDER BY s.ORDINAL_POSITION
  );

  LET cur_cols CURSOR FOR rs_cols;
  FOR rec IN cur_cols DO
    v_col := rec.COLUMN_NAME;

    IF (NOT REGEXP_LIKE(:v_col, '^[A-Za-z_][A-Za-z0-9_]{0,127}$')) THEN
      RAISE invalid_column_ex;
    END IF;

    v_quoted_col := '"' || REPLACE(:v_col, '"', '""') || '"';

    IF (v_insert_cols <> '') THEN
      v_insert_cols := v_insert_cols || ', ';
      v_select_cols := v_select_cols || ', ';
    END IF;
    v_insert_cols := v_insert_cols || v_quoted_col;
    v_select_cols := v_select_cols || 'src.' || v_quoted_col;

    -- Track all business & drifted attributes (exclude natural key and audit timestamp from diff)
    IF (v_col NOT IN ('CUSTOMER_ID', 'UPDATED_AT')) THEN
      IF (v_diff_pred <> '') THEN
        v_diff_pred := v_diff_pred || ' OR ';
        v_hash_parts := v_hash_parts || ', ';
      END IF;
      v_diff_pred := v_diff_pred || '(tgt.' || v_quoted_col || ' IS DISTINCT FROM src.' || v_quoted_col || ')';
      v_hash_parts := v_hash_parts || 'COALESCE(src.' || v_quoted_col || '::VARCHAR, '''')';
    END IF;
  END FOR;

  v_hash_expr := 'SHA2(CONCAT_WS(''|'', ' || :v_hash_parts || '), 256)';

  -- Single atomic transaction: all DML statements read the exact same stream offset,
  -- and ROLLBACK restores the stream offset on any failure.
  BEGIN TRANSACTION;

  -- 1. Hard DELETE expiration: close active version and flag is_deleted = TRUE
  UPDATE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 AS tgt
  SET effective_to = :v_now,
      is_current = FALSE,
      is_deleted = TRUE
  FROM COCO_DB.SOURCE_ERP.STR_CUSTOMERS AS src
  WHERE tgt.customer_id = src.customer_id
    AND tgt.is_current = TRUE
    AND src.METADATA$ACTION = 'DELETE'
    AND src.METADATA$ISUPDATE = FALSE;
  v_deleted_rows := SQLROWCOUNT;

  -- 2. UPDATE expiration: expire current version only when at least one tracked attribute IS DISTINCT FROM
  v_expire_sql :=
    'UPDATE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 AS tgt ' ||
    'SET effective_to = ?, is_current = FALSE ' ||
    'FROM COCO_DB.SOURCE_ERP.STR_CUSTOMERS AS src ' ||
    'WHERE tgt.customer_id = src.customer_id ' ||
    '  AND tgt.is_current = TRUE ' ||
    '  AND src.METADATA$ACTION = ''INSERT'' ' ||
    '  AND (' || :v_diff_pred || ')';
  EXECUTE IMMEDIATE :v_expire_sql USING (v_now);
  v_expired_rows := SQLROWCOUNT;

  -- 3. INSERT new & changed versions (propagating all shared + drifted columns with zero timestamp skew)
  v_insert_sql :=
    'INSERT INTO COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 (' ||
    :v_insert_cols || ', "EFFECTIVE_FROM", "EFFECTIVE_TO", "IS_CURRENT", "IS_DELETED", "ROW_HASH") ' ||
    'SELECT ' || :v_select_cols || ', ?, TO_TIMESTAMP_LTZ(''9999-12-31 23:59:59''), TRUE, FALSE, ' || :v_hash_expr || ' ' ||
    'FROM COCO_DB.SOURCE_ERP.STR_CUSTOMERS AS src ' ||
    'WHERE src.METADATA$ACTION = ''INSERT'' ' ||
    '  AND NOT EXISTS (' ||
    '    SELECT 1 ' ||
    '    FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 AS t ' ||
    '    WHERE t.customer_id = src.customer_id ' ||
    '      AND t.is_current = TRUE' ||
    '  )';
  EXECUTE IMMEDIATE :v_insert_sql USING (v_now);
  v_inserted_rows := SQLROWCOUNT;

  v_total_rows := v_deleted_rows + v_inserted_rows;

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
    'TSK_MERGE_DIM_CUSTOMERS',
    'SP_MERGE_DIM_CUSTOMERS',
    :v_now,
    CURRENT_TIMESTAMP(),
    'SUCCESS',
    :v_total_rows,
    'SCD2 merge complete | inserted=' || :v_inserted_rows ||
    ', expired_updates=' || :v_expired_rows || ', hard_deletes=' || :v_deleted_rows
  );

  COMMIT;

  RETURN 'SCD2 Merge Complete. Inserted: ' || v_inserted_rows ||
         ', Expired: ' || v_expired_rows || ', Deleted: ' || v_deleted_rows;

EXCEPTION
  WHEN OTHER THEN
    ROLLBACK;
    v_err_msg := 'SQLCODE=' || SQLCODE || ' (SQLSTATE=' || SQLSTATE || '); inspect AI_OPS.COCO_EVENT_TABLE for diagnostics';
    v_diag_msg := 'SP_MERGE_DIM_CUSTOMERS failed | SQLCODE=' || SQLCODE || ' | SQLSTATE=' || SQLSTATE;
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
      'TSK_MERGE_DIM_CUSTOMERS',
      'SP_MERGE_DIM_CUSTOMERS',
      :v_now,
      CURRENT_TIMESTAMP(),
      'FAILED',
      0,
      :v_err_msg
    );
    RAISE;
END;
$$;

-- Idempotent initial load: seed pre-existing CUSTOMERS not yet present in DIM_CUSTOMERS_SCD2
INSERT INTO COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 (
  customer_id,
  customer_name,
  email,
  region_id,
  tier,
  updated_at,
  is_deleted,
  effective_from,
  effective_to,
  is_current,
  row_hash
)
SELECT
  c.customer_id,
  c.customer_name,
  c.email,
  c.region_id,
  c.tier,
  c.updated_at,
  FALSE,
  CURRENT_TIMESTAMP(),
  TO_TIMESTAMP_LTZ('9999-12-31 23:59:59'),
  TRUE,
  SHA2(
    CONCAT_WS(
      '|',
      COALESCE(c.customer_name::VARCHAR, ''),
      COALESCE(c.email::VARCHAR, ''),
      COALESCE(c.region_id::VARCHAR, ''),
      COALESCE(c.tier::VARCHAR, '')
    ),
    256
  )
FROM COCO_DB.SOURCE_ERP.CUSTOMERS AS c
WHERE NOT EXISTS (
  SELECT 1
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 AS t
  WHERE t.customer_id = c.customer_id
);
