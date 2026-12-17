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
BEGIN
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

  INSERT INTO OPENFLOW_CTL.PIPELINE_RUN_AUDIT (task_name, status, rows_processed, status_details)
  VALUES ('TSK_MERGE_DIM_CUSTOMERS', 'SUCCESS', SQLROWCOUNT, 'SCD2 merge completed');

  RETURN 'SCD2 Merge Complete';
END;
$$;
