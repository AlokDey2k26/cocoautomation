-- ============================================================================
-- STEP 10: Automated Snowflake Tasks
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

CREATE OR REPLACE TASK TSK_MERGE_DIM_CUSTOMERS
  WAREHOUSE = COMPUTE_WH
  SCHEDULE = '5 MINUTE'
  WHEN SYSTEM$STREAM_HAS_DATA('COCO_DB.SOURCE_ERP.STR_CUSTOMERS')
AS
  CALL COCO_DB.OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS();

ALTER TASK TSK_MERGE_DIM_CUSTOMERS RESUME;
