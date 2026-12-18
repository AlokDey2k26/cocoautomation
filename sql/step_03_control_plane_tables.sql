-- ============================================================================
-- STEP 03: Control Plane & Audit Tables (Non-Destructive, V2)
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

-- 1. Externalized Alert Configuration (zero hardcoded personal emails)
CREATE TABLE IF NOT EXISTS COCO_DB.OPENFLOW_CTL.ALERT_CONFIG (
  config_id                VARCHAR(64)   PRIMARY KEY,
  alert_category           VARCHAR(64)   NOT NULL, -- 'SCHEMA_DRIFT', 'PIPELINE_FAILURE', 'ML_ANOMALY', 'DQ_BREACH'
  channel_type             VARCHAR(32)   NOT NULL, -- 'EMAIL', 'WEBHOOK'
  notification_integration VARCHAR(128)  NOT NULL, -- 'COCO_EMAIL_INT' or 'COCO_WEBHOOK_INT'
  recipient_target         VARCHAR(256)  NOT NULL, -- ops distribution list or webhook route
  is_enabled               BOOLEAN       DEFAULT TRUE,
  updated_at               TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 2. Metadata-Driven Pipeline Table Registry
CREATE TABLE IF NOT EXISTS COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY (
  registry_id       NUMBER AUTOINCREMENT PRIMARY KEY,
  registered_ts     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  source_schema     VARCHAR(128)  DEFAULT 'SOURCE_ERP',
  source_table_name VARCHAR(128)  NOT NULL,
  target_schema     VARCHAR(128)  DEFAULT 'TARGET_MART',
  target_table_name VARCHAR(128)  NOT NULL,
  load_strategy     VARCHAR(32)   NOT NULL, -- 'SCD2_STREAM', 'DYNAMIC_TABLE', 'FACT_MERGE'
  business_key_cols VARCHAR(512)  NOT NULL, -- comma-separated uppercase e.g. 'CUSTOMER_ID'
  tracked_cols      VARCHAR(2000),          -- comma-separated uppercase tracked SCD2 attrs
  is_active         BOOLEAN       DEFAULT TRUE,
  last_ddl_sync_ts  TIMESTAMP_LTZ,
  ddl_sync_hash     VARCHAR(64),
  CONSTRAINT uq_pipeline_registry UNIQUE (source_schema, source_table_name, target_schema, target_table_name)
);

-- Non-destructive V1 -> V2 schema upgrade safety for existing deployments
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  ADD COLUMN IF NOT EXISTS source_schema VARCHAR(128);
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  ADD COLUMN IF NOT EXISTS target_schema VARCHAR(128);
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  ADD COLUMN IF NOT EXISTS load_strategy VARCHAR(32);
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  ADD COLUMN IF NOT EXISTS business_key_cols VARCHAR(512);
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  ADD COLUMN IF NOT EXISTS tracked_cols VARCHAR(2000);
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  ADD COLUMN IF NOT EXISTS registry_id NUMBER;
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  ADD COLUMN IF NOT EXISTS registered_ts TIMESTAMP_LTZ;
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  ADD COLUMN IF NOT EXISTS last_ddl_sync_ts TIMESTAMP_LTZ;
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  ADD COLUMN IF NOT EXISTS ddl_sync_hash VARCHAR(64);

-- 3. Append-Only Schema Drift Audit Log
CREATE TABLE IF NOT EXISTS COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG (
  event_id           VARCHAR(64)   DEFAULT UUID_STRING() PRIMARY KEY,
  event_ts           TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  source_table_name  VARCHAR(128),
  target_table_name  VARCHAR(128)  NOT NULL,
  change_type        VARCHAR(32)   NOT NULL, -- 'ADD_COLUMN', 'DROP_COLUMN_ALERT', 'TYPE_CHANGE_ALERT'
  column_name        VARCHAR(128),
  old_col_definition VARCHAR(256),
  new_col_definition VARCHAR(256),
  action_taken       VARCHAR(64),            -- 'AUTO_ADDED', 'ALERT_ONLY'
  executed_by        VARCHAR(128)  DEFAULT CURRENT_USER()
);

ALTER TABLE COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG
  ADD COLUMN IF NOT EXISTS event_id VARCHAR(64);
ALTER TABLE COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG
  ADD COLUMN IF NOT EXISTS source_table_name VARCHAR(128);
ALTER TABLE COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG
  ADD COLUMN IF NOT EXISTS column_name VARCHAR(128);
ALTER TABLE COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG
  ADD COLUMN IF NOT EXISTS action_taken VARCHAR(64);
ALTER TABLE COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG
  ADD COLUMN IF NOT EXISTS executed_by VARCHAR(128);

-- 4. Append-Only Pipeline Run Audit Telemetry
CREATE TABLE IF NOT EXISTS COCO_DB.OPENFLOW_CTL.PIPELINE_RUN_AUDIT (
  run_id         VARCHAR(64)   DEFAULT UUID_STRING() PRIMARY KEY,
  task_name      VARCHAR(128)  NOT NULL,
  procedure_name VARCHAR(128),
  start_ts       TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  end_ts         TIMESTAMP_LTZ,
  status         VARCHAR(32)   NOT NULL, -- 'SUCCESS', 'FAILED', 'SKIPPED', 'WARNING'
  rows_processed NUMBER        DEFAULT 0,
  status_details VARCHAR(4000)
);

ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_RUN_AUDIT
  ADD COLUMN IF NOT EXISTS procedure_name VARCHAR(128);
ALTER TABLE COCO_DB.OPENFLOW_CTL.PIPELINE_RUN_AUDIT
  ADD COLUMN IF NOT EXISTS end_ts TIMESTAMP_LTZ;
