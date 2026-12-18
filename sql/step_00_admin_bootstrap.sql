-- ============================================================================
-- STEP 00: One-Time Admin Bootstrap (Manual / Break-Glass IaC ONLY)
-- ============================================================================
-- WARNING: NEVER run this script in routine CI/CD (deploy.yml / pr-ci.yml).
-- Execute once manually as ACCOUNTADMIN / SECURITYADMIN during environment
-- provisioning to establish least-privilege RBAC, service users, warehouse,
-- resource monitor, notification integrations, and account-level grants.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Least-Privilege Roles & Role Hierarchy
-- ----------------------------------------------------------------------------
USE ROLE SECURITYADMIN;

CREATE ROLE IF NOT EXISTS COCO_DEPLOY_ROLE
  COMMENT = 'CI/CD deployment owner for COCO_DB schemas and objects';

CREATE ROLE IF NOT EXISTS COCO_TASK_ROLE
  COMMENT = 'Serverless Task Graph & automated pipeline execution role';

CREATE ROLE IF NOT EXISTS COCO_AI_ROLE
  COMMENT = 'Cortex AI/ML, Cortex Search, Cortex Analyst, and Streamlit role';

CREATE ROLE IF NOT EXISTS COCO_ANALYST_ROLE
  COMMENT = 'BI and business analyst read-only role (PII masked)';

CREATE ROLE IF NOT EXISTS COCO_PII_READER
  COMMENT = 'Authorized compliance/support role exempt from PII email masking';

CREATE ROLE IF NOT EXISTS COCO_PR_CI_ROLE
  COMMENT = 'Isolated PR CI role (read-only CLONE on COCO_DB + CREATE DATABASE; zero write/ownership on prod COCO_DB)';

-- Role hierarchy:
--   SYSADMIN <- COCO_DEPLOY_ROLE
--   SYSADMIN <- COCO_TASK_ROLE <- COCO_AI_ROLE
--   SYSADMIN <- COCO_PII_READER <- COCO_ANALYST_ROLE
--   SYSADMIN <- COCO_PR_CI_ROLE (strictly isolated from prod write roles)
GRANT ROLE COCO_ANALYST_ROLE TO ROLE COCO_PII_READER;
GRANT ROLE COCO_AI_ROLE TO ROLE COCO_TASK_ROLE;
GRANT ROLE COCO_DEPLOY_ROLE TO ROLE SYSADMIN;
GRANT ROLE COCO_TASK_ROLE TO ROLE SYSADMIN;
GRANT ROLE COCO_PII_READER TO ROLE SYSADMIN;
GRANT ROLE COCO_PR_CI_ROLE TO ROLE SYSADMIN;

-- ----------------------------------------------------------------------------
-- 2. Dedicated CI/CD Service User Template (Key-Pair JWT Auth Only)
-- ----------------------------------------------------------------------------
-- Replace <REPLACE_WITH_RSA_PUBLIC_KEY_PEM_BODY> with the base64 public key
-- body (no header/footer) before executing in production.
CREATE USER IF NOT EXISTS COCO_CICD_SVC_USER
  TYPE = SERVICE
  RSA_PUBLIC_KEY = '<REPLACE_WITH_RSA_PUBLIC_KEY_PEM_BODY>'
  DEFAULT_ROLE = COCO_DEPLOY_ROLE
  DEFAULT_WAREHOUSE = COCO_ETL_WH
  DEFAULT_NAMESPACE = 'COCO_DB.OPENFLOW_CTL'
  COMMENT = 'Non-interactive production CI/CD deployment service user (JWT key-pair auth)';

GRANT ROLE COCO_DEPLOY_ROLE TO USER COCO_CICD_SVC_USER;

-- Optional dedicated PR CI service user template (matches pr-ci.yml PR_SNOWFLAKE_* secrets):
-- CREATE USER IF NOT EXISTS COCO_PR_CI_SVC_USER
--   TYPE = SERVICE
--   RSA_PUBLIC_KEY = '<REPLACE_WITH_PR_CI_RSA_PUBLIC_KEY_PEM_BODY>'
--   DEFAULT_ROLE = COCO_PR_CI_ROLE
--   DEFAULT_WAREHOUSE = COCO_ETL_WH
--   COMMENT = 'Non-interactive PR CI zero-copy clone test service user (JWT key-pair auth)';
-- GRANT ROLE COCO_PR_CI_ROLE TO USER COCO_PR_CI_SVC_USER;

-- ----------------------------------------------------------------------------
-- 3. Resource Monitor & Dedicated ETL Warehouse
-- ----------------------------------------------------------------------------
USE ROLE ACCOUNTADMIN;

CREATE RESOURCE MONITOR IF NOT EXISTS COCO_ETL_RM
  WITH
    CREDIT_QUOTA = 100
    FREQUENCY = MONTHLY
    START_TIMESTAMP = IMMEDIATELY
    TRIGGERS
      ON 75 PERCENT DO NOTIFY
      ON 90 PERCENT DO NOTIFY
      ON 100 PERCENT DO SUSPEND;

CREATE WAREHOUSE IF NOT EXISTS COCO_ETL_WH
  WITH
    WAREHOUSE_SIZE = 'XSMALL'
    AUTO_SUSPEND = 60
    AUTO_RESUME = TRUE
    INITIALLY_SUSPENDED = TRUE
    RESOURCE_MONITOR = COCO_ETL_RM
    COMMENT = 'Dedicated resource-monitored warehouse for COCO Data & AI Platform';

GRANT USAGE, OPERATE ON WAREHOUSE COCO_ETL_WH TO ROLE COCO_DEPLOY_ROLE;
GRANT USAGE, OPERATE ON WAREHOUSE COCO_ETL_WH TO ROLE COCO_TASK_ROLE;
GRANT USAGE ON WAREHOUSE COCO_ETL_WH TO ROLE COCO_AI_ROLE;
GRANT USAGE ON WAREHOUSE COCO_ETL_WH TO ROLE COCO_ANALYST_ROLE;
GRANT USAGE ON WAREHOUSE COCO_ETL_WH TO ROLE COCO_PR_CI_ROLE;

-- ----------------------------------------------------------------------------
-- 4. Notification Integrations (Zero Hardcoded Personal Emails)
-- ----------------------------------------------------------------------------
-- Replace placeholder ops distribution list and webhook URL with verified
-- enterprise endpoints before running in production.
CREATE NOTIFICATION INTEGRATION IF NOT EXISTS COCO_EMAIL_INT
  TYPE = EMAIL
  ENABLED = TRUE
  ALLOWED_RECIPIENTS = ('data-platform-alerts@example.com')
  COMMENT = 'COCO Platform email alert integration (ops distribution list)';

CREATE NOTIFICATION INTEGRATION IF NOT EXISTS COCO_WEBHOOK_INT
  TYPE = WEBHOOK
  ENABLED = TRUE
  WEBHOOK_URL = 'https://hooks.example.com/services/REPLACE_WITH_OPS_WEBHOOK'
  WEBHOOK_HEADERS = ('Content-Type' = 'application/json')
  WEBHOOK_BODY_TEMPLATE = '{"text": "SNOWFLAKE_WEBHOOK_MESSAGE"}'
  COMMENT = 'COCO Platform webhook integration for Slack/Teams/PagerDuty & task errors';

GRANT USAGE ON INTEGRATION COCO_EMAIL_INT TO ROLE COCO_DEPLOY_ROLE;
GRANT USAGE ON INTEGRATION COCO_EMAIL_INT TO ROLE COCO_TASK_ROLE;
GRANT USAGE ON INTEGRATION COCO_WEBHOOK_INT TO ROLE COCO_DEPLOY_ROLE;
GRANT USAGE ON INTEGRATION COCO_WEBHOOK_INT TO ROLE COCO_TASK_ROLE;

-- ----------------------------------------------------------------------------
-- 5. Database, Schemas & Ownership Transfer to COCO_DEPLOY_ROLE
-- ----------------------------------------------------------------------------
CREATE DATABASE IF NOT EXISTS COCO_DB
  DATA_RETENTION_TIME_IN_DAYS = 90
  COMMENT = 'COCO Data & AI Automation Platform (V2)';

CREATE SCHEMA IF NOT EXISTS COCO_DB.SOURCE_ERP;
CREATE SCHEMA IF NOT EXISTS COCO_DB.TARGET_MART;
CREATE SCHEMA IF NOT EXISTS COCO_DB.OPENFLOW_CTL;
CREATE SCHEMA IF NOT EXISTS COCO_DB.AI_OPS;
CREATE SCHEMA IF NOT EXISTS COCO_DB.GOVERNANCE;

GRANT OWNERSHIP ON DATABASE COCO_DB TO ROLE COCO_DEPLOY_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON SCHEMA COCO_DB.SOURCE_ERP TO ROLE COCO_DEPLOY_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON SCHEMA COCO_DB.TARGET_MART TO ROLE COCO_DEPLOY_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON SCHEMA COCO_DB.OPENFLOW_CTL TO ROLE COCO_DEPLOY_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON SCHEMA COCO_DB.AI_OPS TO ROLE COCO_DEPLOY_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON SCHEMA COCO_DB.GOVERNANCE TO ROLE COCO_DEPLOY_ROLE COPY CURRENT GRANTS;

-- ----------------------------------------------------------------------------
-- 6. Account-Level Least-Privilege Grants (Tasks, Alerts, Governance, Cortex)
-- ----------------------------------------------------------------------------
-- Serverless Task Graph, Alert & DMF execution privileges
GRANT EXECUTE TASK ON ACCOUNT TO ROLE COCO_TASK_ROLE;
GRANT EXECUTE MANAGED TASK ON ACCOUNT TO ROLE COCO_TASK_ROLE;
GRANT EXECUTE ALERT ON ACCOUNT TO ROLE COCO_TASK_ROLE;
GRANT EXECUTE DATA METRIC FUNCTION ON ACCOUNT TO ROLE COCO_TASK_ROLE;

GRANT EXECUTE TASK ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE;
GRANT EXECUTE MANAGED TASK ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE;
GRANT EXECUTE ALERT ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE;
GRANT EXECUTE DATA METRIC FUNCTION ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE;

-- Governance & Dynamic Data Masking administration privileges
GRANT APPLY MASKING POLICY ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE;
GRANT APPLY TAG ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE;

-- Snowflake Cortex AI & ML database role grants
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE COCO_DEPLOY_ROLE;
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE COCO_TASK_ROLE;
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE COCO_AI_ROLE;
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE COCO_ANALYST_ROLE;

-- ----------------------------------------------------------------------------
-- 7. Dedicated PR CI Role Grants (Read-Only CLONE on Prod + Ephemeral DBs)
-- ----------------------------------------------------------------------------
-- Matches .github/workflows/pr-ci.yml (environment: pr-ci, PR_SNOWFLAKE_*).
-- Allows zero-copy CLONE of COCO_DB into COCO_DB_PR_<num> and full DDL/test
-- inside the cloned database with ZERO write or ownership on production COCO_DB.
GRANT CREATE DATABASE ON ACCOUNT TO ROLE COCO_PR_CI_ROLE;
GRANT USAGE ON DATABASE COCO_DB TO ROLE COCO_PR_CI_ROLE;
GRANT USAGE ON ALL SCHEMAS IN DATABASE COCO_DB TO ROLE COCO_PR_CI_ROLE;
GRANT USAGE ON FUTURE SCHEMAS IN DATABASE COCO_DB TO ROLE COCO_PR_CI_ROLE;
GRANT SELECT ON ALL TABLES IN DATABASE COCO_DB TO ROLE COCO_PR_CI_ROLE;
GRANT SELECT ON FUTURE TABLES IN DATABASE COCO_DB TO ROLE COCO_PR_CI_ROLE;
GRANT SELECT ON ALL DYNAMIC TABLES IN DATABASE COCO_DB TO ROLE COCO_PR_CI_ROLE;
GRANT SELECT ON FUTURE DYNAMIC TABLES IN DATABASE COCO_DB TO ROLE COCO_PR_CI_ROLE;
GRANT USAGE ON INTEGRATION COCO_EMAIL_INT TO ROLE COCO_PR_CI_ROLE;
GRANT USAGE ON INTEGRATION COCO_WEBHOOK_INT TO ROLE COCO_PR_CI_ROLE;
GRANT EXECUTE TASK ON ACCOUNT TO ROLE COCO_PR_CI_ROLE;
GRANT EXECUTE MANAGED TASK ON ACCOUNT TO ROLE COCO_PR_CI_ROLE;
GRANT EXECUTE ALERT ON ACCOUNT TO ROLE COCO_PR_CI_ROLE;
GRANT EXECUTE DATA METRIC FUNCTION ON ACCOUNT TO ROLE COCO_PR_CI_ROLE;
GRANT APPLY MASKING POLICY ON ACCOUNT TO ROLE COCO_PR_CI_ROLE;
GRANT APPLY TAG ON ACCOUNT TO ROLE COCO_PR_CI_ROLE;
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE COCO_PR_CI_ROLE;

-- ----------------------------------------------------------------------------
-- 8. Account Event Table Attachment (Observability & Telemetry)
-- ----------------------------------------------------------------------------
CREATE EVENT TABLE IF NOT EXISTS COCO_DB.AI_OPS.COCO_EVENT_TABLE
  COMMENT = 'Centralized telemetry and logging event table for COCO Platform';

GRANT OWNERSHIP ON EVENT TABLE COCO_DB.AI_OPS.COCO_EVENT_TABLE
  TO ROLE COCO_DEPLOY_ROLE COPY CURRENT GRANTS;

ALTER ACCOUNT SET EVENT_TABLE = COCO_DB.AI_OPS.COCO_EVENT_TABLE;
