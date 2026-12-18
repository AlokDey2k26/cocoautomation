-- ============================================================================
-- STEP 01: Database & Core Schemas (Non-Destructive, V2)
-- ============================================================================
CREATE DATABASE IF NOT EXISTS COCO_DB
  COMMENT = 'COCO Enterprise Data & AI Automation Platform';

USE DATABASE COCO_DB;

CREATE SCHEMA IF NOT EXISTS COCO_DB.SOURCE_ERP
  COMMENT = 'Bronze/Raw normalized ERP source tables and CDC streams';

CREATE SCHEMA IF NOT EXISTS COCO_DB.TARGET_MART
  COMMENT = 'Gold/Analytics curated SCD2 dimensions, facts, Dynamic Tables, and Cortex Search';

CREATE SCHEMA IF NOT EXISTS COCO_DB.OPENFLOW_CTL
  COMMENT = 'Control plane registry, append-only audit logs, alert config, drift/SCD2 procedures, and Serverless Task Graph';

CREATE SCHEMA IF NOT EXISTS COCO_DB.AI_OPS
  COMMENT = 'Cortex AI enrichment tables, ML anomaly and forecasting models, Event Table, DMFs, and Alerts';

CREATE SCHEMA IF NOT EXISTS COCO_DB.GOVERNANCE
  COMMENT = 'PII classification tags and Dynamic Data Masking policies';
