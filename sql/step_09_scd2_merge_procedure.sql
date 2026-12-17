-- ============================================================================
-- STEP 09: SCD Type 2 Merge Procedure + Pipeline Run Audit
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

CREATE OR REPLACE PROCEDURE SP_MERGE_DIM_CUSTOMERS()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
  v_rows NUMBER DEFAULT 0;
BEGIN
  -- Single transaction so both DML statements read the same stream offset;
  -- otherwise the first statement's auto-commit consumes the stream.
  BEGIN TRANSACTION;

  -- Expire existing current records that changed
  UPDATE TARGET_MART.DIM_CUSTOMERS_SCD2 tgt
  SET effective_to = CURRENT_TIMESTAMP(),
      is_current = FALSE
  FROM SOURCE_ERP.STR_CUSTOMERS src
  WHERE tgt.customer_id = src.customer_id
    AND tgt.is_current = TRUE
    AND src.METADATA$ACTION = 'INSERT';

  -- Insert new / updated current versions
  INSERT INTO TARGET_MART.DIM_CUSTOMERS_SCD2 (customer_id, customer_name, email, region_id, tier)
  SELECT customer_id, customer_name, email, region_id, tier
  FROM SOURCE_ERP.STR_CUSTOMERS
  WHERE METADATA$ACTION = 'INSERT';
  v_rows := SQLROWCOUNT;

  INSERT INTO OPENFLOW_CTL.PIPELINE_RUN_AUDIT (task_name, status, rows_processed, status_details)
  VALUES ('TSK_MERGE_DIM_CUSTOMERS', 'SUCCESS', :v_rows, 'SCD2 merge completed');

  COMMIT;
  RETURN 'SCD2 Merge Complete. Rows merged: ' || v_rows;
EXCEPTION
  WHEN OTHER THEN
    ROLLBACK;
    INSERT INTO OPENFLOW_CTL.PIPELINE_RUN_AUDIT (task_name, status, rows_processed, status_details)
    VALUES ('TSK_MERGE_DIM_CUSTOMERS', 'FAILED', 0, :SQLERRM);
    RAISE;
END;
$$;

-- Initial load: seed rows existing before the stream was created (idempotent)
INSERT INTO TARGET_MART.DIM_CUSTOMERS_SCD2 (customer_id, customer_name, email, region_id, tier)
SELECT c.customer_id, c.customer_name, c.email, c.region_id, c.tier
FROM SOURCE_ERP.CUSTOMERS c
WHERE NOT EXISTS (
  SELECT 1 FROM TARGET_MART.DIM_CUSTOMERS_SCD2 t WHERE t.customer_id = c.customer_id
);
