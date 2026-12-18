-- ============================================================================
-- Step 13: Snowflake Cortex ML Anomaly Detection & 30-Day Forecasting
-- ============================================================================
-- Target Database : COCO_DB
-- Target Schema   : AI_OPS
-- Execution Role  : COCO_DEPLOY_ROLE (DDL) / COCO_TASK_ROLE or COCO_AI_ROLE (CALL)
-- Design Notes    :
--   - Strictly non-destructive (CREATE TABLE IF NOT EXISTS for ML output tables).
--   - Continuous zero-filled daily date spine per product_id for demand ML.
--   - EXECUTE AS CALLER stored procedure matching step_10 Task Graph contract:
--     COCO_DB.AI_OPS.SP_RUN_ML_ANOMALY_AND_FORECAST().
--   - Gracefully skips with WARNING audit entry when < 14 days of history exist.
-- ============================================================================

USE DATABASE COCO_DB;

-- ----------------------------------------------------------------------------
-- 1. Time-Series Training & Scoring Views (COCO_DB.AI_OPS)
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW COCO_DB.AI_OPS.VW_ML_DAILY_REVENUE AS
SELECT
  order_date::TIMESTAMP_NTZ            AS ts,
  SUM(total_amount)::FLOAT             AS daily_revenue
FROM COCO_DB.TARGET_MART.DT_FACT_ORDERS
WHERE order_date IS NOT NULL
GROUP BY order_date::TIMESTAMP_NTZ;

-- Strict train/eval split for SNOWFLAKE.ML.ANOMALY_DETECTION:
-- All evaluation timestamps must be strictly after MAX(ts) in fitting data,
-- while keeping at least 12 historical points in the fitting baseline.
CREATE OR REPLACE VIEW COCO_DB.AI_OPS.VW_ML_DAILY_REVENUE_TRAIN AS
WITH ranked AS (
  SELECT
    ts,
    daily_revenue,
    ROW_NUMBER() OVER (ORDER BY ts DESC) AS rn_desc,
    COUNT(*) OVER ()                     AS total_days
  FROM COCO_DB.AI_OPS.VW_ML_DAILY_REVENUE
)
SELECT ts, daily_revenue
FROM ranked
WHERE rn_desc > LEAST(10, GREATEST(1, total_days - 12));

CREATE OR REPLACE VIEW COCO_DB.AI_OPS.VW_ML_DAILY_REVENUE_EVAL AS
WITH ranked AS (
  SELECT
    ts,
    daily_revenue,
    ROW_NUMBER() OVER (ORDER BY ts DESC) AS rn_desc,
    COUNT(*) OVER ()                     AS total_days
  FROM COCO_DB.AI_OPS.VW_ML_DAILY_REVENUE
)
SELECT ts, daily_revenue
FROM ranked
WHERE rn_desc <= LEAST(10, GREATEST(1, total_days - 12));

CREATE OR REPLACE VIEW COCO_DB.AI_OPS.VW_ML_DAILY_SHIPMENT_DELAYS AS
SELECT
  shipped_date::TIMESTAMP_NTZ          AS ts,
  AVG(days_to_ship)::FLOAT             AS avg_days_to_ship,
  SUM(IFF(is_delayed, 1, 0))::FLOAT    AS delayed_count
FROM COCO_DB.TARGET_MART.DT_FACT_SHIPMENTS
WHERE shipped_date IS NOT NULL
GROUP BY shipped_date::TIMESTAMP_NTZ;

CREATE OR REPLACE VIEW COCO_DB.AI_OPS.VW_ML_DAILY_SHIPMENT_DELAYS_TRAIN AS
WITH ranked AS (
  SELECT
    ts,
    avg_days_to_ship,
    delayed_count,
    ROW_NUMBER() OVER (ORDER BY ts DESC) AS rn_desc,
    COUNT(*) OVER ()                     AS total_days
  FROM COCO_DB.AI_OPS.VW_ML_DAILY_SHIPMENT_DELAYS
)
SELECT ts, avg_days_to_ship, delayed_count
FROM ranked
WHERE rn_desc > LEAST(10, GREATEST(1, total_days - 12));

CREATE OR REPLACE VIEW COCO_DB.AI_OPS.VW_ML_DAILY_SHIPMENT_DELAYS_EVAL AS
WITH ranked AS (
  SELECT
    ts,
    avg_days_to_ship,
    delayed_count,
    ROW_NUMBER() OVER (ORDER BY ts DESC) AS rn_desc,
    COUNT(*) OVER ()                     AS total_days
  FROM COCO_DB.AI_OPS.VW_ML_DAILY_SHIPMENT_DELAYS
)
SELECT ts, avg_days_to_ship, delayed_count
FROM ranked
WHERE rn_desc <= LEAST(10, GREATEST(1, total_days - 12));

CREATE OR REPLACE VIEW COCO_DB.AI_OPS.VW_ML_DAILY_PRODUCT_DEMAND AS
WITH date_bounds AS (
  SELECT
    MIN(order_date) AS min_dt,
    MAX(order_date) AS max_dt
  FROM COCO_DB.SOURCE_ERP.ORDERS
  WHERE order_date IS NOT NULL
),
date_spine AS (
  SELECT
    DATEADD('day', SEQ4(), b.min_dt)::TIMESTAMP_NTZ AS ts
  FROM date_bounds AS b,
    TABLE(GENERATOR(ROWCOUNT => 3650))
  WHERE b.min_dt IS NOT NULL
    AND DATEADD('day', SEQ4(), b.min_dt) <= b.max_dt
),
distinct_products AS (
  SELECT DISTINCT product_id::VARCHAR AS series_id
  FROM COCO_DB.SOURCE_ERP.ORDER_ITEMS
  WHERE product_id IS NOT NULL
),
raw_daily_demand AS (
  SELECT
    o.order_date::TIMESTAMP_NTZ        AS ts,
    oi.product_id::VARCHAR             AS series_id,
    SUM(oi.quantity)::FLOAT            AS daily_qty
  FROM COCO_DB.SOURCE_ERP.ORDER_ITEMS AS oi
  INNER JOIN COCO_DB.SOURCE_ERP.ORDERS AS o
    ON oi.order_id = o.order_id
  WHERE o.order_date IS NOT NULL
    AND oi.product_id IS NOT NULL
  GROUP BY
    o.order_date::TIMESTAMP_NTZ,
    oi.product_id::VARCHAR
)
SELECT
  d.ts,
  p.series_id,
  COALESCE(r.daily_qty, 0.0)::FLOAT    AS daily_qty
FROM date_spine AS d
CROSS JOIN distinct_products AS p
LEFT JOIN raw_daily_demand AS r
  ON d.ts = r.ts
  AND p.series_id = r.series_id;

-- ----------------------------------------------------------------------------
-- 2. ML Output Tables (Non-Destructive)
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS COCO_DB.AI_OPS.ML_REVENUE_ANOMALIES (
  ts           TIMESTAMP_NTZ   PRIMARY KEY,
  y            FLOAT,
  forecast     FLOAT,
  lower_bound  FLOAT,
  upper_bound  FLOAT,
  is_anomaly   BOOLEAN,
  percentile   FLOAT,
  distance     FLOAT,
  detected_at  TIMESTAMP_LTZ   DEFAULT CURRENT_TIMESTAMP()
);

CREATE TABLE IF NOT EXISTS COCO_DB.AI_OPS.ML_SHIPMENT_ANOMALIES (
  ts           TIMESTAMP_NTZ   PRIMARY KEY,
  y            FLOAT,
  forecast     FLOAT,
  lower_bound  FLOAT,
  upper_bound  FLOAT,
  is_anomaly   BOOLEAN,
  percentile   FLOAT,
  distance     FLOAT,
  detected_at  TIMESTAMP_LTZ   DEFAULT CURRENT_TIMESTAMP()
);

CREATE TABLE IF NOT EXISTS COCO_DB.AI_OPS.ML_REVENUE_FORECAST_30D (
  ts           TIMESTAMP_NTZ   PRIMARY KEY,
  forecast     FLOAT,
  lower_bound  FLOAT,
  upper_bound  FLOAT,
  generated_at TIMESTAMP_LTZ   DEFAULT CURRENT_TIMESTAMP()
);

CREATE TABLE IF NOT EXISTS COCO_DB.AI_OPS.ML_DEMAND_FORECAST_30D (
  series_id    VARCHAR(64)     NOT NULL,
  ts           TIMESTAMP_NTZ   NOT NULL,
  forecast     FLOAT,
  lower_bound  FLOAT,
  upper_bound  FLOAT,
  generated_at TIMESTAMP_LTZ   DEFAULT CURRENT_TIMESTAMP(),
  CONSTRAINT pk_ml_demand_forecast_30d PRIMARY KEY (series_id, ts)
);

-- ----------------------------------------------------------------------------
-- 3. ML Anomaly Detection & Forecast Refresh Procedure (EXECUTE AS CALLER)
-- ----------------------------------------------------------------------------

CREATE OR REPLACE PROCEDURE COCO_DB.AI_OPS.SP_RUN_ML_ANOMALY_AND_FORECAST()
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
  v_start_ts              TIMESTAMP_LTZ := CURRENT_TIMESTAMP();
  v_rev_days              NUMBER := 0;
  v_ship_days             NUMBER := 0;
  v_min_demand_series_days NUMBER := 0;
  v_rev_anom_rows         NUMBER := 0;
  v_ship_anom_rows        NUMBER := 0;
  v_rev_fcst_rows         NUMBER := 0;
  v_dem_fcst_rows         NUMBER := 0;
  v_total_rows            NUMBER := 0;
  v_err_msg               VARCHAR(4000);
BEGIN
  SELECT COUNT(DISTINCT ts) INTO :v_rev_days
  FROM COCO_DB.AI_OPS.VW_ML_DAILY_REVENUE;

  SELECT COUNT(DISTINCT ts) INTO :v_ship_days
  FROM COCO_DB.AI_OPS.VW_ML_DAILY_SHIPMENT_DELAYS;

  SELECT COALESCE(MIN(series_day_count), 0) INTO :v_min_demand_series_days
  FROM (
    SELECT series_id, COUNT(DISTINCT ts) AS series_day_count
    FROM COCO_DB.AI_OPS.VW_ML_DAILY_PRODUCT_DEMAND
    GROUP BY series_id
  );

  -- Require at least 14 distinct daily points before fitting Cortex ML models
  IF (:v_rev_days < 14) THEN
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
      'TSK_ML_ANOMALY_AND_FORECAST',
      'AI_OPS.SP_RUN_ML_ANOMALY_AND_FORECAST',
      :v_start_ts,
      CURRENT_TIMESTAMP(),
      'WARNING',
      0,
      'Skipped ML training: only ' || :v_rev_days::VARCHAR || ' distinct revenue days available (minimum 14 required).'
    );
    RETURN 'WARNING: Insufficient history (' || :v_rev_days::VARCHAR || ' days < 14); ML refresh skipped.';
  END IF;

  -- --------------------------------------------------------------------------
  -- 3.1 Revenue Anomaly Detection
  -- --------------------------------------------------------------------------
  CREATE OR REPLACE SNOWFLAKE.ML.ANOMALY_DETECTION COCO_DB.AI_OPS.ML_REVENUE_ANOMALY_MODEL(
    INPUT_DATA => SYSTEM$REFERENCE('VIEW', 'COCO_DB.AI_OPS.VW_ML_DAILY_REVENUE_TRAIN'),
    TIMESTAMP_COLNAME => 'TS',
    TARGET_COLNAME => 'DAILY_REVENUE',
    LABEL_COLNAME => ''
  );

  CALL COCO_DB.AI_OPS.ML_REVENUE_ANOMALY_MODEL!DETECT_ANOMALIES(
    INPUT_DATA => SYSTEM$REFERENCE('VIEW', 'COCO_DB.AI_OPS.VW_ML_DAILY_REVENUE_EVAL'),
    TIMESTAMP_COLNAME => 'TS',
    TARGET_COLNAME => 'DAILY_REVENUE',
    CONFIG_OBJECT => {'prediction_interval': 0.95}
  );

  MERGE INTO COCO_DB.AI_OPS.ML_REVENUE_ANOMALIES AS tgt
  USING (
    SELECT
      "TS"::TIMESTAMP_NTZ         AS ts,
      "Y"::FLOAT                  AS y,
      "FORECAST"::FLOAT           AS forecast,
      "LOWER_BOUND"::FLOAT        AS lower_bound,
      "UPPER_BOUND"::FLOAT        AS upper_bound,
      "IS_ANOMALY"::BOOLEAN       AS is_anomaly,
      "PERCENTILE"::FLOAT         AS percentile,
      "DISTANCE"::FLOAT           AS distance
    FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
  ) AS src
  ON tgt.ts = src.ts
  WHEN MATCHED THEN UPDATE SET
    tgt.y           = src.y,
    tgt.forecast    = src.forecast,
    tgt.lower_bound = src.lower_bound,
    tgt.upper_bound = src.upper_bound,
    tgt.is_anomaly  = src.is_anomaly,
    tgt.percentile  = src.percentile,
    tgt.distance    = src.distance,
    tgt.detected_at = CURRENT_TIMESTAMP()
  WHEN NOT MATCHED THEN INSERT (
    ts, y, forecast, lower_bound, upper_bound, is_anomaly, percentile, distance, detected_at
  ) VALUES (
    src.ts, src.y, src.forecast, src.lower_bound, src.upper_bound,
    src.is_anomaly, src.percentile, src.distance, CURRENT_TIMESTAMP()
  );

  v_rev_anom_rows := SQLROWCOUNT;

  -- --------------------------------------------------------------------------
  -- 3.2 Shipment Delay Anomaly Detection (when >= 14 shipment days exist)
  -- --------------------------------------------------------------------------
  IF (:v_ship_days >= 14) THEN
    CREATE OR REPLACE SNOWFLAKE.ML.ANOMALY_DETECTION COCO_DB.AI_OPS.ML_SHIPMENT_DELAY_ANOMALY_MODEL(
      INPUT_DATA => SYSTEM$REFERENCE('VIEW', 'COCO_DB.AI_OPS.VW_ML_DAILY_SHIPMENT_DELAYS_TRAIN'),
      TIMESTAMP_COLNAME => 'TS',
      TARGET_COLNAME => 'AVG_DAYS_TO_SHIP',
      LABEL_COLNAME => ''
    );

    CALL COCO_DB.AI_OPS.ML_SHIPMENT_DELAY_ANOMALY_MODEL!DETECT_ANOMALIES(
      INPUT_DATA => SYSTEM$REFERENCE('VIEW', 'COCO_DB.AI_OPS.VW_ML_DAILY_SHIPMENT_DELAYS_EVAL'),
      TIMESTAMP_COLNAME => 'TS',
      TARGET_COLNAME => 'AVG_DAYS_TO_SHIP',
      CONFIG_OBJECT => {'prediction_interval': 0.95}
    );

    MERGE INTO COCO_DB.AI_OPS.ML_SHIPMENT_ANOMALIES AS tgt
    USING (
      SELECT
        "TS"::TIMESTAMP_NTZ         AS ts,
        "Y"::FLOAT                  AS y,
        "FORECAST"::FLOAT           AS forecast,
        "LOWER_BOUND"::FLOAT        AS lower_bound,
        "UPPER_BOUND"::FLOAT        AS upper_bound,
        "IS_ANOMALY"::BOOLEAN       AS is_anomaly,
        "PERCENTILE"::FLOAT         AS percentile,
        "DISTANCE"::FLOAT           AS distance
      FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
    ) AS src
    ON tgt.ts = src.ts
    WHEN MATCHED THEN UPDATE SET
      tgt.y           = src.y,
      tgt.forecast    = src.forecast,
      tgt.lower_bound = src.lower_bound,
      tgt.upper_bound = src.upper_bound,
      tgt.is_anomaly  = src.is_anomaly,
      tgt.percentile  = src.percentile,
      tgt.distance    = src.distance,
      tgt.detected_at = CURRENT_TIMESTAMP()
    WHEN NOT MATCHED THEN INSERT (
      ts, y, forecast, lower_bound, upper_bound, is_anomaly, percentile, distance, detected_at
    ) VALUES (
      src.ts, src.y, src.forecast, src.lower_bound, src.upper_bound,
      src.is_anomaly, src.percentile, src.distance, CURRENT_TIMESTAMP()
    );

    v_ship_anom_rows := SQLROWCOUNT;
  END IF;

  -- --------------------------------------------------------------------------
  -- 3.3 30-Day Daily Revenue Forecast
  -- --------------------------------------------------------------------------
  CREATE OR REPLACE SNOWFLAKE.ML.FORECAST COCO_DB.AI_OPS.ML_REVENUE_FORECAST_MODEL(
    INPUT_DATA => SYSTEM$REFERENCE('VIEW', 'COCO_DB.AI_OPS.VW_ML_DAILY_REVENUE'),
    TIMESTAMP_COLNAME => 'TS',
    TARGET_COLNAME => 'DAILY_REVENUE'
  );

  CALL COCO_DB.AI_OPS.ML_REVENUE_FORECAST_MODEL!FORECAST(
    FORECASTING_PERIODS => 30,
    CONFIG_OBJECT => {'prediction_interval': 0.95}
  );

  MERGE INTO COCO_DB.AI_OPS.ML_REVENUE_FORECAST_30D AS tgt
  USING (
    SELECT
      "TS"::TIMESTAMP_NTZ           AS ts,
      "FORECAST"::FLOAT             AS forecast,
      "LOWER_BOUND"::FLOAT          AS lower_bound,
      "UPPER_BOUND"::FLOAT          AS upper_bound
    FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
  ) AS src
  ON tgt.ts = src.ts
  WHEN MATCHED THEN UPDATE SET
    tgt.forecast     = src.forecast,
    tgt.lower_bound  = src.lower_bound,
    tgt.upper_bound  = src.upper_bound,
    tgt.generated_at = CURRENT_TIMESTAMP()
  WHEN NOT MATCHED THEN INSERT (
    ts, forecast, lower_bound, upper_bound, generated_at
  ) VALUES (
    src.ts, src.forecast, src.lower_bound, src.upper_bound, CURRENT_TIMESTAMP()
  );

  v_rev_fcst_rows := SQLROWCOUNT;

  -- --------------------------------------------------------------------------
  -- 3.4 30-Day Multi-Series Product Demand Forecast (MIN(series_day_count) >= 14)
  -- --------------------------------------------------------------------------
  IF (:v_min_demand_series_days >= 14) THEN
    CREATE OR REPLACE SNOWFLAKE.ML.FORECAST COCO_DB.AI_OPS.ML_DEMAND_FORECAST_MODEL(
      INPUT_DATA => SYSTEM$REFERENCE('VIEW', 'COCO_DB.AI_OPS.VW_ML_DAILY_PRODUCT_DEMAND'),
      SERIES_COLNAME => 'SERIES_ID',
      TIMESTAMP_COLNAME => 'TS',
      TARGET_COLNAME => 'DAILY_QTY'
    );

    CALL COCO_DB.AI_OPS.ML_DEMAND_FORECAST_MODEL!FORECAST(
      FORECASTING_PERIODS => 30,
      CONFIG_OBJECT => {'prediction_interval': 0.95}
    );

    MERGE INTO COCO_DB.AI_OPS.ML_DEMAND_FORECAST_30D AS tgt
    USING (
      SELECT
        REPLACE("SERIES"::VARCHAR, '"', '') AS series_id,
        "TS"::TIMESTAMP_NTZ                 AS ts,
        "FORECAST"::FLOAT                   AS forecast,
        "LOWER_BOUND"::FLOAT                AS lower_bound,
        "UPPER_BOUND"::FLOAT                AS upper_bound
      FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
    ) AS src
    ON tgt.series_id = src.series_id
      AND tgt.ts = src.ts
    WHEN MATCHED THEN UPDATE SET
      tgt.forecast     = src.forecast,
      tgt.lower_bound  = src.lower_bound,
      tgt.upper_bound  = src.upper_bound,
      tgt.generated_at = CURRENT_TIMESTAMP()
    WHEN NOT MATCHED THEN INSERT (
      series_id, ts, forecast, lower_bound, upper_bound, generated_at
    ) VALUES (
      src.series_id, src.ts, src.forecast, src.lower_bound, src.upper_bound, CURRENT_TIMESTAMP()
    );

    v_dem_fcst_rows := SQLROWCOUNT;
  END IF;

  v_total_rows := v_rev_anom_rows + v_ship_anom_rows + v_rev_fcst_rows + v_dem_fcst_rows;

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
    'TSK_ML_ANOMALY_AND_FORECAST',
    'AI_OPS.SP_RUN_ML_ANOMALY_AND_FORECAST',
    :v_start_ts,
    CURRENT_TIMESTAMP(),
    'SUCCESS',
    :v_total_rows,
    'ML refresh completed: rev_anomalies=' || :v_rev_anom_rows::VARCHAR
      || ', ship_anomalies=' || :v_ship_anom_rows::VARCHAR
      || ', rev_forecast_30d=' || :v_rev_fcst_rows::VARCHAR
      || ', demand_forecast_30d=' || :v_dem_fcst_rows::VARCHAR
  );

  RETURN 'SUCCESS: rev_anomalies=' || :v_rev_anom_rows::VARCHAR
    || ', ship_anomalies=' || :v_ship_anom_rows::VARCHAR
    || ', rev_forecast_30d=' || :v_rev_fcst_rows::VARCHAR
    || ', demand_forecast_30d=' || :v_dem_fcst_rows::VARCHAR;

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
      'TSK_ML_ANOMALY_AND_FORECAST',
      'AI_OPS.SP_RUN_ML_ANOMALY_AND_FORECAST',
      :v_start_ts,
      CURRENT_TIMESTAMP(),
      'FAILED',
      0,
      :v_err_msg
    );
    RAISE;
END;
$$;
