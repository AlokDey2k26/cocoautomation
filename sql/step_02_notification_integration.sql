-- ============================================================================
-- STEP 02: Non-Privileged Alert Configuration Table & Seeding
-- ============================================================================
-- Runs as COCO_DEPLOY_ROLE in routine CI/CD (zero ACCOUNTADMIN required).
-- Account-level notification integrations (COCO_EMAIL_INT, COCO_WEBHOOK_INT)
-- are provisioned once via sql/step_00_admin_bootstrap.sql.
--
-- Override default ops recipients per environment via Snowflake session
-- variables before running this script:
--   SET COCO_OPS_EMAIL   = 'ops-alerts@your-org.example';
--   SET COCO_OPS_WEBHOOK = 'ops-channel-primary';
-- ============================================================================

USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

SET ops_email_target = COALESCE(
  GETVARIABLE('COCO_OPS_EMAIL'),
  'data-platform-alerts@example.com'
);
SET ops_webhook_route = COALESCE(
  GETVARIABLE('COCO_OPS_WEBHOOK'),
  'ops-alerts-primary'
);

CREATE TABLE IF NOT EXISTS COCO_DB.OPENFLOW_CTL.ALERT_CONFIG (
  config_id                VARCHAR(64)    PRIMARY KEY,
  alert_category           VARCHAR(64)    NOT NULL,
  channel_type             VARCHAR(32)    NOT NULL,
  notification_integration VARCHAR(128)   NOT NULL,
  recipient_target         VARCHAR(256)   NOT NULL,
  is_enabled               BOOLEAN        DEFAULT TRUE,
  updated_at               TIMESTAMP_LTZ  DEFAULT CURRENT_TIMESTAMP()
)
COMMENT = 'Externalized alert routing table for schema drift, pipeline failures, ML anomalies, and DQ breaches';

MERGE INTO COCO_DB.OPENFLOW_CTL.ALERT_CONFIG AS tgt
USING (
  SELECT
    'CFG_SCHEMA_DRIFT_EMAIL' AS config_id,
    'SCHEMA_DRIFT'           AS alert_category,
    'EMAIL'                  AS channel_type,
    'COCO_EMAIL_INT'         AS notification_integration,
    $ops_email_target        AS recipient_target,
    TRUE                     AS is_enabled
  UNION ALL
  SELECT
    'CFG_SCHEMA_DRIFT_WEBHOOK',
    'SCHEMA_DRIFT',
    'WEBHOOK',
    'COCO_WEBHOOK_INT',
    $ops_webhook_route,
    TRUE
  UNION ALL
  SELECT
    'CFG_PIPELINE_FAILURE_EMAIL',
    'PIPELINE_FAILURE',
    'EMAIL',
    'COCO_EMAIL_INT',
    $ops_email_target,
    TRUE
  UNION ALL
  SELECT
    'CFG_PIPELINE_FAILURE_WEBHOOK',
    'PIPELINE_FAILURE',
    'WEBHOOK',
    'COCO_WEBHOOK_INT',
    $ops_webhook_route,
    TRUE
  UNION ALL
  SELECT
    'CFG_ML_ANOMALY_EMAIL',
    'ML_ANOMALY',
    'EMAIL',
    'COCO_EMAIL_INT',
    $ops_email_target,
    TRUE
  UNION ALL
  SELECT
    'CFG_ML_ANOMALY_WEBHOOK',
    'ML_ANOMALY',
    'WEBHOOK',
    'COCO_WEBHOOK_INT',
    $ops_webhook_route,
    TRUE
  UNION ALL
  SELECT
    'CFG_DQ_BREACH_EMAIL',
    'DQ_BREACH',
    'EMAIL',
    'COCO_EMAIL_INT',
    $ops_email_target,
    TRUE
  UNION ALL
  SELECT
    'CFG_DQ_BREACH_WEBHOOK',
    'DQ_BREACH',
    'WEBHOOK',
    'COCO_WEBHOOK_INT',
    $ops_webhook_route,
    TRUE
) AS src
  ON tgt.config_id = src.config_id
WHEN MATCHED THEN
  UPDATE SET
    tgt.alert_category           = src.alert_category,
    tgt.channel_type             = src.channel_type,
    tgt.notification_integration = src.notification_integration,
    tgt.recipient_target         = IFF(
      src.channel_type = 'EMAIL'
      AND src.recipient_target = 'data-platform-alerts@example.com'
      AND tgt.recipient_target IS NOT NULL
      AND tgt.recipient_target <> 'data-platform-alerts@example.com',
      tgt.recipient_target,
      src.recipient_target
    ),
    tgt.is_enabled               = src.is_enabled,
    tgt.updated_at               = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN
  INSERT (
    config_id,
    alert_category,
    channel_type,
    notification_integration,
    recipient_target,
    is_enabled,
    updated_at
  )
  VALUES (
    src.config_id,
    src.alert_category,
    src.channel_type,
    src.notification_integration,
    src.recipient_target,
    src.is_enabled,
    CURRENT_TIMESTAMP()
  );
