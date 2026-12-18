-- ============================================================================
-- Step 14: Data Quality DMFs, Event Table & Metadata-Driven Snowflake Alerts
-- ============================================================================
-- Target Database : COCO_DB
-- Target Schema   : AI_OPS (Event Table, Custom DMF, DQ Log, Procedure, Alerts)
-- Execution Role  : COCO_DEPLOY_ROLE (DDL) / COCO_TASK_ROLE (Execution)
-- Design Notes    :
--   - Zero ACCOUNTADMIN usage (account-level Event Table attachment lives in
--     step_00_admin_bootstrap.sql).
--   - Strictly non-destructive (CREATE ... IF NOT EXISTS for stateful tables).
--   - Zero hardcoded personal emails: all 4 Alerts dynamically read enabled
--     recipients from COCO_DB.OPENFLOW_CTL.ALERT_CONFIG using local bind vars.
-- ============================================================================

USE DATABASE COCO_DB;

-- ----------------------------------------------------------------------------
-- 1. Telemetry Event Table (COCO_DB.AI_OPS)
-- ----------------------------------------------------------------------------
-- Note: Account-level attachment (ALTER ACCOUNT SET EVENT_TABLE =
-- COCO_DB.AI_OPS.COCO_EVENT_TABLE) is executed once in step_00_admin_bootstrap.sql.

CREATE EVENT TABLE IF NOT EXISTS COCO_DB.AI_OPS.COCO_EVENT_TABLE;

-- ----------------------------------------------------------------------------
-- 2. Custom Data Metric Function: SCD2 Single Current Row Invariant
-- ----------------------------------------------------------------------------

-- Note: Data Metric Functions require Snowflake Enterprise Edition or higher;
-- executed via dynamic SQL inside EXCEPTION block so Standard Edition accounts
-- never fail at compile time and still deploy SP_RUN_DQ_OBSERVABILITY_SUMMARY and all 4 Alerts.
EXECUTE IMMEDIATE
$$
BEGIN
  EXECUTE IMMEDIATE 'CREATE DATA METRIC FUNCTION IF NOT EXISTS COCO_DB.AI_OPS.DMF_SCD2_SINGLE_CURRENT_ROW(arg_t TABLE (customer_id NUMBER, is_current BOOLEAN)) RETURNS NUMBER COMMENT = ''Returns count of customer_ids with more than 1 current SCD2 row (0 = healthy).'' AS ''SELECT COUNT(*) FROM (SELECT customer_id FROM arg_t WHERE is_current = TRUE GROUP BY customer_id HAVING COUNT(*) > 1)''';
  EXECUTE IMMEDIATE 'ALTER TABLE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 SET DATA_METRIC_SCHEDULE = ''USING CRON 0 * * * * UTC''';
  EXECUTE IMMEDIATE 'ALTER DYNAMIC TABLE COCO_DB.TARGET_MART.DT_FACT_ORDERS SET DATA_METRIC_SCHEDULE = ''USING CRON 0 * * * * UTC''';
  EXECUTE IMMEDIATE 'ALTER DYNAMIC TABLE COCO_DB.TARGET_MART.DT_INVENTORY_HEALTH SET DATA_METRIC_SCHEDULE = ''USING CRON 0 * * * * UTC''';
EXCEPTION WHEN OTHER THEN NULL;
END;
$$;

EXECUTE IMMEDIATE
$$
BEGIN
  BEGIN
    EXECUTE IMMEDIATE 'ALTER TABLE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 ADD DATA METRIC FUNCTION SNOWFLAKE.CORE.NULL_COUNT ON (customer_id)';
  EXCEPTION WHEN OTHER THEN NULL;
  END;

  BEGIN
    EXECUTE IMMEDIATE 'ALTER TABLE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 ADD DATA METRIC FUNCTION COCO_DB.AI_OPS.DMF_SCD2_SINGLE_CURRENT_ROW ON (customer_id, is_current)';
  EXCEPTION WHEN OTHER THEN NULL;
  END;

  BEGIN
    EXECUTE IMMEDIATE 'ALTER TABLE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 ADD DATA METRIC FUNCTION SNOWFLAKE.CORE.FRESHNESS ON (effective_from)';
  EXCEPTION WHEN OTHER THEN NULL;
  END;

  BEGIN
    EXECUTE IMMEDIATE 'ALTER DYNAMIC TABLE COCO_DB.TARGET_MART.DT_FACT_ORDERS ADD DATA METRIC FUNCTION SNOWFLAKE.CORE.DUPLICATE_COUNT ON (order_id)';
  EXCEPTION WHEN OTHER THEN NULL;
  END;

  BEGIN
    EXECUTE IMMEDIATE 'ALTER DYNAMIC TABLE COCO_DB.TARGET_MART.DT_FACT_ORDERS ADD DATA METRIC FUNCTION SNOWFLAKE.CORE.NULL_COUNT ON (customer_id)';
  EXCEPTION WHEN OTHER THEN NULL;
  END;

  BEGIN
    EXECUTE IMMEDIATE 'ALTER DYNAMIC TABLE COCO_DB.TARGET_MART.DT_INVENTORY_HEALTH ADD DATA METRIC FUNCTION SNOWFLAKE.CORE.NULL_COUNT ON (product_id)';
  EXCEPTION WHEN OTHER THEN NULL;
  END;
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. Data Quality Observability Log Table (Non-Destructive)
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS COCO_DB.AI_OPS.DQ_OBSERVABILITY_LOG (
  check_id        VARCHAR(64)     DEFAULT UUID_STRING() PRIMARY KEY,
  checked_at      TIMESTAMP_LTZ   DEFAULT CURRENT_TIMESTAMP(),
  table_name      VARCHAR(256)    NOT NULL,
  metric_name     VARCHAR(128)    NOT NULL,
  metric_value    NUMBER,
  threshold_value NUMBER,
  breach_count    NUMBER          DEFAULT 0,
  status          VARCHAR(32)     NOT NULL, -- 'PASS', 'BREACH'
  details         VARCHAR(2000)
);

-- ----------------------------------------------------------------------------
-- 5. DQ Observability Summary Procedure (EXECUTE AS CALLER)
-- ----------------------------------------------------------------------------

CREATE OR REPLACE PROCEDURE COCO_DB.AI_OPS.SP_RUN_DQ_OBSERVABILITY_SUMMARY()
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
  v_start_ts           TIMESTAMP_LTZ := CURRENT_TIMESTAMP();
  v_scd2_dup_current   NUMBER := 0;
  v_cust_null_id       NUMBER := 0;
  v_orders_dup_id      NUMBER := 0;
  v_orders_null_cust   NUMBER := 0;
  v_inv_null_prod      NUMBER := 0;
  v_total_breaches     NUMBER := 0;
  v_run_status         VARCHAR(32);
  v_err_msg            VARCHAR(4000);
BEGIN
  -- Evaluate SCD2 single-current-row invariant (works on both Standard and Enterprise Edition)
  SELECT COUNT(*) INTO :v_scd2_dup_current
  FROM (
    SELECT customer_id
    FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
    WHERE is_current = TRUE
    GROUP BY customer_id
    HAVING COUNT(*) > 1
  );

  -- Evaluate NULL_COUNT on DIM_CUSTOMERS_SCD2.customer_id
  SELECT COUNT(*) INTO :v_cust_null_id
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  WHERE customer_id IS NULL;

  -- Evaluate DUPLICATE_COUNT on DT_FACT_ORDERS.order_id
  SELECT COUNT(*) INTO :v_orders_dup_id
  FROM (
    SELECT order_id
    FROM COCO_DB.TARGET_MART.DT_FACT_ORDERS
    GROUP BY order_id
    HAVING COUNT(*) > 1
  );

  -- Evaluate NULL_COUNT on DT_FACT_ORDERS.customer_id
  SELECT COUNT(*) INTO :v_orders_null_cust
  FROM COCO_DB.TARGET_MART.DT_FACT_ORDERS
  WHERE customer_id IS NULL;

  -- Evaluate NULL_COUNT on DT_INVENTORY_HEALTH.product_id
  SELECT COUNT(*) INTO :v_inv_null_prod
  FROM COCO_DB.TARGET_MART.DT_INVENTORY_HEALTH
  WHERE product_id IS NULL;

  -- Persist all 5 DQ check snapshots to DQ_OBSERVABILITY_LOG
  INSERT INTO COCO_DB.AI_OPS.DQ_OBSERVABILITY_LOG (
    table_name, metric_name, metric_value, threshold_value, breach_count, status, details
  )
  SELECT
    table_name,
    metric_name,
    metric_value,
    0                                         AS threshold_value,
    IFF(metric_value > 0, metric_value, 0)    AS breach_count,
    IFF(metric_value > 0, 'BREACH', 'PASS')   AS status,
    details
  FROM (
    SELECT
      'TARGET_MART.DIM_CUSTOMERS_SCD2' AS table_name,
      'DMF_SCD2_SINGLE_CURRENT_ROW'    AS metric_name,
      :v_scd2_dup_current              AS metric_value,
      'Customers with >1 current SCD2 row' AS details
    UNION ALL
    SELECT
      'TARGET_MART.DIM_CUSTOMERS_SCD2',
      'NULL_COUNT(customer_id)',
      :v_cust_null_id,
      'Null business keys in DIM_CUSTOMERS_SCD2'
    UNION ALL
    SELECT
      'TARGET_MART.DT_FACT_ORDERS',
      'DUPLICATE_COUNT(order_id)',
      :v_orders_dup_id,
      'Duplicate order_id values in DT_FACT_ORDERS'
    UNION ALL
    SELECT
      'TARGET_MART.DT_FACT_ORDERS',
      'NULL_COUNT(customer_id)',
      :v_orders_null_cust,
      'Null customer_id foreign keys in DT_FACT_ORDERS'
    UNION ALL
    SELECT
      'TARGET_MART.DT_INVENTORY_HEALTH',
      'NULL_COUNT(product_id)',
      :v_inv_null_prod,
      'Null product_id keys in DT_INVENTORY_HEALTH'
  );

  v_total_breaches := v_scd2_dup_current + v_cust_null_id + v_orders_dup_id
                    + v_orders_null_cust + v_inv_null_prod;
  v_run_status := IFF(v_total_breaches > 0, 'WARNING', 'SUCCESS');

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
    'TSK_DQ_OBSERVABILITY_CHECK',
    'AI_OPS.SP_RUN_DQ_OBSERVABILITY_SUMMARY',
    :v_start_ts,
    CURRENT_TIMESTAMP(),
    :v_run_status,
    5,
    'DQ summary completed: total_breaches=' || :v_total_breaches::VARCHAR
      || ' (scd2_dup=' || :v_scd2_dup_current::VARCHAR
      || ', cust_null=' || :v_cust_null_id::VARCHAR
      || ', orders_dup=' || :v_orders_dup_id::VARCHAR
      || ', orders_null_cust=' || :v_orders_null_cust::VARCHAR
      || ', inv_null_prod=' || :v_inv_null_prod::VARCHAR || ')'
  );

  RETURN :v_run_status || ': evaluated 5 DQ checks, total_breaches=' || :v_total_breaches::VARCHAR;

EXCEPTION
  WHEN OTHER THEN
    v_err_msg := 'SQLCODE=' || SQLCODE || ' (SQLSTATE=' || SQLSTATE || '); inspect AI_OPS.COCO_EVENT_TABLE for diagnostics';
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
      'TSK_DQ_OBSERVABILITY_CHECK',
      'AI_OPS.SP_RUN_DQ_OBSERVABILITY_SUMMARY',
      :v_start_ts,
      CURRENT_TIMESTAMP(),
      'FAILED',
      0,
      :v_err_msg
    );
    RAISE;
END;
$$;

-- ----------------------------------------------------------------------------
-- 6. Four Metadata-Driven Snowflake Alerts (COCO_DB.AI_OPS)
--    All alert destinations are loaded dynamically from OPENFLOW_CTL.ALERT_CONFIG
-- ----------------------------------------------------------------------------

-- 6.1 Pipeline Failure Alert
CREATE OR REPLACE ALERT COCO_DB.AI_OPS.ALT_PIPELINE_FAILURE
  WAREHOUSE = COCO_ETL_WH
  SCHEDULE = '15 MINUTE'
  IF (
    EXISTS (
      SELECT 1
      FROM COCO_DB.OPENFLOW_CTL.PIPELINE_RUN_AUDIT
      WHERE status = 'FAILED'
        AND start_ts >= DATEADD('minute', -15, CURRENT_TIMESTAMP())
    )
  )
  THEN
    BEGIN
      LET v_failed_cnt NUMBER := 0;
      LET v_summary VARCHAR(4000) := '';
      LET v_integration VARCHAR(128);
      LET v_recipient VARCHAR(256);
      LET v_subject VARCHAR(512);
      LET v_body VARCHAR(4000);

      SELECT
        COUNT(*),
        COALESCE(
          NULLIF(LEFT(LISTAGG(DISTINCT task_name || ' (' || COALESCE(procedure_name, 'N/A') || ')', ', '), 2000), ''),
          'Unnamed pipeline task'
        )
      INTO :v_failed_cnt, :v_summary
      FROM COCO_DB.OPENFLOW_CTL.PIPELINE_RUN_AUDIT
      WHERE status = 'FAILED'
        AND start_ts >= DATEADD('minute', -15, CURRENT_TIMESTAMP());

      v_subject := '[COCO Platform] Pipeline Failure Alert (' || :v_failed_cnt::VARCHAR || ' failures)';
      v_body := 'Detected ' || :v_failed_cnt::VARCHAR
        || ' failed pipeline run(s) in the last 15 minutes across: ' || :v_summary
        || '. Inspect OPENFLOW_CTL.PIPELINE_RUN_AUDIT and AI_OPS.COCO_EVENT_TABLE for diagnostics.';

      LET cur_routes CURSOR FOR
        SELECT channel_type, notification_integration, recipient_target
        FROM COCO_DB.OPENFLOW_CTL.ALERT_CONFIG
        WHERE alert_category = 'PIPELINE_FAILURE'
          AND is_enabled = TRUE;

      FOR rec IN cur_routes DO
        BEGIN
          v_integration := rec.notification_integration;
          v_recipient := rec.recipient_target;
          IF (UPPER(rec.channel_type) = 'EMAIL') THEN
            CALL SYSTEM$SEND_EMAIL(:v_integration, :v_recipient, :v_subject, :v_body);
          ELSE
            CALL SYSTEM$SEND_SNOWFLAKE_NOTIFICATION(
              SNOWFLAKE.NOTIFICATION.TEXT_PLAIN(:v_body),
              SNOWFLAKE.NOTIFICATION.INTEGRATION(:v_integration)
            );
          END IF;
        EXCEPTION WHEN OTHER THEN NULL;
        END;
      END FOR;
    END;

-- 6.2 Breaking Schema Drift Alert (DROP_COLUMN_ALERT / TYPE_CHANGE_ALERT)
CREATE OR REPLACE ALERT COCO_DB.AI_OPS.ALT_SCHEMA_DRIFT_BREAKING
  WAREHOUSE = COCO_ETL_WH
  SCHEDULE = '15 MINUTE'
  IF (
    EXISTS (
      SELECT 1
      FROM COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG
      WHERE change_type IN ('DROP_COLUMN_ALERT', 'TYPE_CHANGE_ALERT')
        AND event_ts >= DATEADD('minute', -15, CURRENT_TIMESTAMP())
    )
  )
  THEN
    BEGIN
      LET v_drift_cnt NUMBER := 0;
      LET v_summary VARCHAR(4000) := '';
      LET v_integration VARCHAR(128);
      LET v_recipient VARCHAR(256);
      LET v_subject VARCHAR(512);
      LET v_body VARCHAR(4000);

      SELECT
        COUNT(*),
        COALESCE(
          NULLIF(LEFT(LISTAGG(target_table_name || '.' || COALESCE(column_name, '*') || ' [' || change_type || ']', ' | '), 3000), ''),
          'Breaking schema drift detected'
        )
      INTO :v_drift_cnt, :v_summary
      FROM COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG
      WHERE change_type IN ('DROP_COLUMN_ALERT', 'TYPE_CHANGE_ALERT')
        AND event_ts >= DATEADD('minute', -15, CURRENT_TIMESTAMP());

      v_subject := '[COCO Platform] Breaking Schema Drift Alert (' || :v_drift_cnt::VARCHAR || ' events)';
      v_body := 'Detected breaking schema drift events requiring review: ' || :v_summary;

      LET cur_routes CURSOR FOR
        SELECT channel_type, notification_integration, recipient_target
        FROM COCO_DB.OPENFLOW_CTL.ALERT_CONFIG
        WHERE alert_category = 'SCHEMA_DRIFT'
          AND is_enabled = TRUE;

      FOR rec IN cur_routes DO
        BEGIN
          v_integration := rec.notification_integration;
          v_recipient := rec.recipient_target;
          IF (UPPER(rec.channel_type) = 'EMAIL') THEN
            CALL SYSTEM$SEND_EMAIL(:v_integration, :v_recipient, :v_subject, :v_body);
          ELSE
            CALL SYSTEM$SEND_SNOWFLAKE_NOTIFICATION(
              SNOWFLAKE.NOTIFICATION.TEXT_PLAIN(:v_body),
              SNOWFLAKE.NOTIFICATION.INTEGRATION(:v_integration)
            );
          END IF;
        EXCEPTION WHEN OTHER THEN NULL;
        END;
      END FOR;
    END;

-- 6.3 Revenue Anomaly Alert
CREATE OR REPLACE ALERT COCO_DB.AI_OPS.ALT_REVENUE_ANOMALY
  WAREHOUSE = COCO_ETL_WH
  SCHEDULE = '60 MINUTE'
  IF (
    EXISTS (
      SELECT 1
      FROM COCO_DB.AI_OPS.ML_REVENUE_ANOMALIES
      WHERE is_anomaly = TRUE
        AND detected_at >= DATEADD('minute', -60, CURRENT_TIMESTAMP())
    )
  )
  THEN
    BEGIN
      LET v_anom_cnt NUMBER := 0;
      LET v_summary VARCHAR(4000) := '';
      LET v_integration VARCHAR(128);
      LET v_recipient VARCHAR(256);
      LET v_subject VARCHAR(512);
      LET v_body VARCHAR(4000);

      SELECT
        COUNT(*),
        COALESCE(
          NULLIF(LEFT(LISTAGG(TO_VARCHAR(ts, 'YYYY-MM-DD') || ' actual=' || ROUND(y, 2)::VARCHAR || ' forecast=' || ROUND(forecast, 2)::VARCHAR, ' | '), 3000), ''),
          'Revenue anomaly detected'
        )
      INTO :v_anom_cnt, :v_summary
      FROM COCO_DB.AI_OPS.ML_REVENUE_ANOMALIES
      WHERE is_anomaly = TRUE
        AND detected_at >= DATEADD('minute', -60, CURRENT_TIMESTAMP());

      v_subject := '[COCO Platform] Cortex ML Revenue Anomaly Alert (' || :v_anom_cnt::VARCHAR || ' anomalies)';
      v_body := 'Detected revenue anomalies in the last 60 minutes: ' || :v_summary;

      LET cur_routes CURSOR FOR
        SELECT channel_type, notification_integration, recipient_target
        FROM COCO_DB.OPENFLOW_CTL.ALERT_CONFIG
        WHERE alert_category = 'ML_ANOMALY'
          AND is_enabled = TRUE;

      FOR rec IN cur_routes DO
        BEGIN
          v_integration := rec.notification_integration;
          v_recipient := rec.recipient_target;
          IF (UPPER(rec.channel_type) = 'EMAIL') THEN
            CALL SYSTEM$SEND_EMAIL(:v_integration, :v_recipient, :v_subject, :v_body);
          ELSE
            CALL SYSTEM$SEND_SNOWFLAKE_NOTIFICATION(
              SNOWFLAKE.NOTIFICATION.TEXT_PLAIN(:v_body),
              SNOWFLAKE.NOTIFICATION.INTEGRATION(:v_integration)
            );
          END IF;
        EXCEPTION WHEN OTHER THEN NULL;
        END;
      END FOR;
    END;

-- 6.4 Data Quality Breach Alert
CREATE OR REPLACE ALERT COCO_DB.AI_OPS.ALT_DQ_BREACH
  WAREHOUSE = COCO_ETL_WH
  SCHEDULE = '60 MINUTE'
  IF (
    EXISTS (
      SELECT 1
      FROM COCO_DB.AI_OPS.DQ_OBSERVABILITY_LOG
      WHERE breach_count > 0
        AND checked_at >= DATEADD('minute', -60, CURRENT_TIMESTAMP())
      UNION ALL
      SELECT 1
      WHERE (
        SELECT COCO_DB.AI_OPS.DMF_SCD2_SINGLE_CURRENT_ROW(
          SELECT customer_id, is_current FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
        )
      ) > 0
    )
  )
  THEN
    BEGIN
      LET v_breach_cnt NUMBER := 0;
      LET v_summary VARCHAR(4000) := '';
      LET v_integration VARCHAR(128);
      LET v_recipient VARCHAR(256);
      LET v_subject VARCHAR(512);
      LET v_body VARCHAR(4000);

      SELECT
        COALESCE(SUM(breach_count), 0),
        COALESCE(
          NULLIF(LEFT(LISTAGG(table_name || '.' || metric_name || '=' || metric_value::VARCHAR, ' | '), 3000), ''),
          'SCD2 single-current-row invariant breached'
        )
      INTO :v_breach_cnt, :v_summary
      FROM COCO_DB.AI_OPS.DQ_OBSERVABILITY_LOG
      WHERE breach_count > 0
        AND checked_at >= DATEADD('minute', -60, CURRENT_TIMESTAMP());

      v_subject := '[COCO Platform] Data Quality Breach Alert (breaches=' || :v_breach_cnt::VARCHAR || ')';
      v_body := 'Detected Data Quality / DMF breaches: ' || :v_summary;

      LET cur_routes CURSOR FOR
        SELECT channel_type, notification_integration, recipient_target
        FROM COCO_DB.OPENFLOW_CTL.ALERT_CONFIG
        WHERE alert_category = 'DQ_BREACH'
          AND is_enabled = TRUE;

      FOR rec IN cur_routes DO
        BEGIN
          v_integration := rec.notification_integration;
          v_recipient := rec.recipient_target;
          IF (UPPER(rec.channel_type) = 'EMAIL') THEN
            CALL SYSTEM$SEND_EMAIL(:v_integration, :v_recipient, :v_subject, :v_body);
          ELSE
            CALL SYSTEM$SEND_SNOWFLAKE_NOTIFICATION(
              SNOWFLAKE.NOTIFICATION.TEXT_PLAIN(:v_body),
              SNOWFLAKE.NOTIFICATION.INTEGRATION(:v_integration)
            );
          END IF;
        EXCEPTION WHEN OTHER THEN NULL;
        END;
      END FOR;
    END;

-- Resume all 4 alerts
ALTER ALERT COCO_DB.AI_OPS.ALT_PIPELINE_FAILURE RESUME;
ALTER ALERT COCO_DB.AI_OPS.ALT_SCHEMA_DRIFT_BREAKING RESUME;
ALTER ALERT COCO_DB.AI_OPS.ALT_REVENUE_ANOMALY RESUME;
ALTER ALERT COCO_DB.AI_OPS.ALT_DQ_BREACH RESUME;
