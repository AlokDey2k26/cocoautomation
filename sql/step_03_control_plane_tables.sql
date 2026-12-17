-- ============================================================================
-- STEP 03: Control Plane & Audit Tables
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

CREATE OR REPLACE TABLE PIPELINE_TABLE_REGISTRY (
  registered_ts TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  source_table_name VARCHAR,
  target_table_name VARCHAR,
  is_active BOOLEAN DEFAULT TRUE,
  last_ddl_sync_ts TIMESTAMP_LTZ,
  ddl_sync_hash VARCHAR
);

CREATE OR REPLACE TABLE SCHEMA_DRIFT_AUDIT_LOG (
  event_ts TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  target_table_name VARCHAR,
  change_type VARCHAR,
  old_col_definition VARCHAR,
  new_col_definition VARCHAR
);

CREATE OR REPLACE TABLE PIPELINE_RUN_AUDIT (
  run_id VARCHAR DEFAULT UUID_STRING(),
  task_name VARCHAR,
  start_ts TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  status VARCHAR,
  rows_processed NUMBER,
  status_details VARCHAR
);
