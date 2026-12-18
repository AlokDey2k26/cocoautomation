# 02. Data & AI Engineering Specification — COCO Platform (V2)

This document defines the exact schemas, table columns, Dynamic Table contracts, stored procedure signatures, Cortex AI/ML objects, Data Metric Functions, Semantic Model, and Streamlit Control Tower specifications. All 3 Developer Agents MUST adhere to these exact identifiers so cross-module references compile and execute cleanly.

---

## 1. Control Plane Tables (`COCO_DB.OPENFLOW_CTL`)

### 1.1 `OPENFLOW_CTL.ALERT_CONFIG` (Owned by Developer 3 — `step_02_notification_integration.sql`)
Externalizes all alert destinations (zero hardcoded personal emails in SQL).
```sql
CREATE TABLE IF NOT EXISTS COCO_DB.OPENFLOW_CTL.ALERT_CONFIG (
  config_id                VARCHAR(64)    PRIMARY KEY,
  alert_category           VARCHAR(64)    NOT NULL, -- 'SCHEMA_DRIFT', 'PIPELINE_FAILURE', 'ML_ANOMALY', 'DQ_BREACH'
  channel_type             VARCHAR(32)    NOT NULL, -- 'EMAIL', 'WEBHOOK'
  notification_integration VARCHAR(128)   NOT NULL, -- 'COCO_EMAIL_INT' or 'COCO_WEBHOOK_INT'
  recipient_target         VARCHAR(256)   NOT NULL, -- ops distribution list or webhook route
  is_enabled               BOOLEAN        DEFAULT TRUE,
  updated_at               TIMESTAMP_LTZ  DEFAULT CURRENT_TIMESTAMP()
);
```

### 1.2 `OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY` (`step_03_control_plane_tables.sql`)
Actively read and updated by `SP_SYNC_SCHEMA_DRIFT` and `SP_SYNC_ALL_REGISTERED_DRIFT`.
```sql
CREATE TABLE IF NOT EXISTS COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY (
  registry_id        NUMBER AUTOINCREMENT PRIMARY KEY,
  registered_ts      TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  source_schema      VARCHAR(128)  DEFAULT 'SOURCE_ERP',
  source_table_name  VARCHAR(128)  NOT NULL,
  target_schema      VARCHAR(128)  DEFAULT 'TARGET_MART',
  target_table_name  VARCHAR(128)  NOT NULL,
  load_strategy      VARCHAR(32)   NOT NULL, -- 'SCD2_STREAM', 'DYNAMIC_TABLE', 'FACT_MERGE'
  business_key_cols  VARCHAR(512)  NOT NULL, -- comma-separated uppercase e.g. 'CUSTOMER_ID'
  tracked_cols       VARCHAR(2000),          -- comma-separated uppercase tracked SCD2 attrs e.g. 'CUSTOMER_NAME,EMAIL,REGION_ID,TIER'
  is_active          BOOLEAN       DEFAULT TRUE,
  last_ddl_sync_ts   TIMESTAMP_LTZ,
  ddl_sync_hash      VARCHAR(64),
  CONSTRAINT uq_pipeline_registry UNIQUE (source_schema, source_table_name, target_schema, target_table_name)
);
```

### 1.3 `OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG` (`step_03_control_plane_tables.sql`)
Append-only audit log for `COCO_TASK_ROLE` (`INSERT`/`SELECT` only).
```sql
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
```

### 1.4 `OPENFLOW_CTL.PIPELINE_RUN_AUDIT` (`step_03_control_plane_tables.sql`)
Append-only run telemetry for all procedures and tasks.
```sql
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
```

---

## 2. Source ERP Tables (`COCO_DB.SOURCE_ERP` — `step_04` & `step_06`)

All 10 tables MUST use `CREATE TABLE IF NOT EXISTS` (never `CREATE OR REPLACE`) with `CHANGE_TRACKING = TRUE` enabled in `step_06_cdc_streams.sql`:
1. `REGIONS` (`region_id`, `region_name`, `country_code`, `updated_at`)
2. `CUSTOMERS` (`customer_id`, `customer_name`, `email`, `region_id`, `tier`, `updated_at`)
3. `SUPPLIERS` (`supplier_id`, `supplier_name`, `contact_email`, `region_id`, `updated_at`)
4. `PRODUCT_CATEGORIES` (`category_id`, `category_name`, `updated_at`)
5. `PRODUCTS` (`product_id`, `product_name`, `category_id`, `supplier_id`, `unit_price NUMBER(12,2)`, `updated_at`)
6. `WAREHOUSES` (`warehouse_id`, `warehouse_name`, `region_id`, `updated_at`)
7. `INVENTORY` (`inventory_id`, `warehouse_id`, `product_id`, `qty_on_hand`, `updated_at`)
8. `ORDERS` (`order_id`, `customer_id`, `order_date`, `order_status`, `total_amount NUMBER(14,2)`, `updated_at`)
9. `ORDER_ITEMS` (`order_item_id`, `order_id`, `product_id`, `quantity`, `line_total NUMBER(14,2)`, `updated_at`)
10. `SHIPMENTS` (`shipment_id`, `order_id`, `warehouse_id`, `shipped_date`, `carrier`, `shipment_status`, `updated_at`)

**CDC Streams (`step_06_cdc_streams.sql`)**:
- `ALTER TABLE SOURCE_ERP.<table_name> SET CHANGE_TRACKING = TRUE;` for all 10 tables.
- `CREATE STREAM IF NOT EXISTS SOURCE_ERP.STR_CUSTOMERS ON TABLE SOURCE_ERP.CUSTOMERS SHOW_INITIAL_ROWS = TRUE;`
- Do NOT create unconsumed streams (`STR_PRODUCTS`, `STR_ORDERS` are superseded by Dynamic Tables so no stream goes stale).

**Seed Data (`step_05_source_seed_data.sql`)**:
- Must use idempotent `MERGE INTO` statements across all 10 tables.
- Seed rich realistic data (at least 4 regions, 8 customers, 4 suppliers, 4 categories, 8 products, 4 warehouses, 12 inventory rows, 35+ historical orders spanning the past 45 days so ML Anomaly Detection & 30-day Forecasting have sufficient time-series points, 60+ order items, and 35+ shipments including some delayed shipments).

---

## 3. Target Mart Tables & Dynamic Tables (`COCO_DB.TARGET_MART` — `step_07`)

### 3.1 Physical Curated Tables (Non-Destructive)
- `TARGET_MART.DIM_CUSTOMERS_SCD2`:
  - `customer_sk NUMBER AUTOINCREMENT PRIMARY KEY`, `customer_id NUMBER NOT NULL`, `customer_name VARCHAR(150)`, `email VARCHAR(150)`, `region_id NUMBER`, `tier VARCHAR(50)`, `is_deleted BOOLEAN DEFAULT FALSE`, `effective_from TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()`, `effective_to TIMESTAMP_LTZ DEFAULT TO_TIMESTAMP_LTZ('9999-12-31 23:59:59')`, `is_current BOOLEAN DEFAULT TRUE`, `row_hash VARCHAR(64)`
- `TARGET_MART.FACT_ORDERS`:
  - `order_id NUMBER PRIMARY KEY`, `customer_id NUMBER`, `order_date DATE`, `order_status VARCHAR(50)`, `total_amount NUMBER(14,2)`, `loaded_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()`

### 3.2 Five Snowflake Dynamic Tables (`CREATE OR ALTER DYNAMIC TABLE` / `CREATE DYNAMIC TABLE IF NOT EXISTS`)
Use warehouse `COMPUTE_WH` (or session warehouse via `WAREHOUSE = COMPUTE_WH` / configurable) and explicit `TARGET_LAG`:

1. **`TARGET_MART.DT_DIM_CUSTOMERS_SCD2`** (`TARGET_LAG = '5 minutes'`):
   - Joins `TARGET_MART.DIM_CUSTOMERS_SCD2 c` LEFT JOIN `SOURCE_ERP.REGIONS r ON c.region_id = r.region_id`.
   - Columns: `customer_sk`, `customer_id`, `customer_name`, `email`, `region_id`, `region_name`, `country_code`, `tier`, `is_deleted`, `effective_from`, `effective_to`, `is_current`.
2. **`TARGET_MART.DT_FACT_ORDERS`** (`TARGET_LAG = '5 minutes'`):
   - Joins `SOURCE_ERP.ORDERS o`, aggregated `SOURCE_ERP.ORDER_ITEMS oi` (`item_line_count`, `total_units`), `SOURCE_ERP.CUSTOMERS c`, `SOURCE_ERP.REGIONS r`.
   - Columns: `order_id`, `customer_id`, `customer_name`, `customer_tier`, `region_id`, `region_name`, `country_code`, `order_date`, `order_status`, `total_amount`, `item_line_count`, `total_units`, `updated_at`.
3. **`TARGET_MART.DT_DIM_PRODUCTS`** (`TARGET_LAG = '15 minutes'`):
   - Joins `SOURCE_ERP.PRODUCTS p`, `SOURCE_ERP.PRODUCT_CATEGORIES pc`, `SOURCE_ERP.SUPPLIERS s`, `SOURCE_ERP.REGIONS r`.
   - Columns: `product_id`, `product_name`, `category_id`, `category_name`, `supplier_id`, `supplier_name`, `supplier_region`, `unit_price`, `updated_at`.
4. **`TARGET_MART.DT_FACT_SHIPMENTS`** (`TARGET_LAG = '5 minutes'`):
   - Joins `SOURCE_ERP.SHIPMENTS sh`, `SOURCE_ERP.ORDERS o`, `SOURCE_ERP.WAREHOUSES w`, `SOURCE_ERP.REGIONS r`.
   - Columns: `shipment_id`, `order_id`, `customer_id`, `warehouse_id`, `warehouse_name`, `warehouse_region`, `order_date`, `shipped_date`, `carrier`, `shipment_status`, `days_to_ship` (`DATEDIFF('day', o.order_date, sh.shipped_date)`), `is_delayed` (`CASE WHEN DATEDIFF('day', o.order_date, sh.shipped_date) > 3 OR sh.shipment_status = 'DELAYED' THEN TRUE ELSE FALSE END`), `updated_at`.
5. **`TARGET_MART.DT_INVENTORY_HEALTH`** (`TARGET_LAG = '15 minutes'`):
   - Joins `SOURCE_ERP.INVENTORY i`, `SOURCE_ERP.PRODUCTS p`, `SOURCE_ERP.PRODUCT_CATEGORIES pc`, `SOURCE_ERP.WAREHOUSES w`, `SOURCE_ERP.REGIONS r`.
   - Columns: `inventory_id`, `warehouse_id`, `warehouse_name`, `warehouse_region`, `product_id`, `product_name`, `category_name`, `qty_on_hand`, `unit_price`, `inventory_value` (`i.qty_on_hand * p.unit_price`), `stock_status` (`CRITICAL` < 25, `LOW` < 100, `HEALTHY` <= 1000, `OVERSTOCK` > 1000), `updated_at`.

### 3.3 Registry Population (`step_07_target_mart_tables.sql`)
Idempotent `MERGE INTO OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY` registering all active pipelines (`CUSTOMERS -> DIM_CUSTOMERS_SCD2` as `SCD2_STREAM`, plus `ORDERS -> DT_FACT_ORDERS`, `PRODUCTS -> DT_DIM_PRODUCTS`, `SHIPMENTS -> DT_FACT_SHIPMENTS`, `INVENTORY -> DT_INVENTORY_HEALTH` as `DYNAMIC_TABLE`).

---

## 4. Core Stored Procedures (`COCO_DB.OPENFLOW_CTL`)

### 4.1 `OPENFLOW_CTL.SP_SYNC_SCHEMA_DRIFT(SRC_TABLE VARCHAR, TGT_TABLE VARCHAR)` (`step_08`)
- **Execution Mode**: `EXECUTE AS CALLER`
- **Security Controls**:
  1. Regex validation: both `SRC_TABLE` and `TGT_TABLE` MUST match `^[A-Za-z_][A-Za-z0-9_]{0,127}$`; otherwise raise custom exception.
  2. Registry allowlist validation: `(UPPER(SRC_TABLE), UPPER(TGT_TABLE))` MUST exist in `OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY` with `is_active = TRUE` and `load_strategy = 'SCD2_STREAM'` (or physical table target).
  3. All dynamic SQL identifiers MUST be double-quoted (`"` || REPLACE(ident, '"', '""') || `"`).
- **Precision-Preserving Type Reconstruction**:
  - `NUMBER`/`DECIMAL`/`NUMERIC`: `NUMBER(<NUMERIC_PRECISION>,<NUMERIC_SCALE>)`
  - `TEXT`/`VARCHAR`: `VARCHAR(<CHARACTER_MAXIMUM_LENGTH>)`
  - `TIMESTAMP_*`: `<DATA_TYPE>(<DATETIME_PRECISION>)` when non-null, else `<DATA_TYPE>`
  - Other types (`BOOLEAN`, `DATE`, `FLOAT`, `VARIANT`, `OBJECT`, `ARRAY`): exact `DATA_TYPE`.
- **Drift Modes Handled**:
  1. `ADD_COLUMN`: Executes `ALTER TABLE "COCO_DB"."TARGET_MART"."<TGT>" ADD COLUMN "<COL>" <FULL_TYPE>`, logs `AUTO_ADDED` to `SCHEMA_DRIFT_AUDIT_LOG`.
  2. `DROP_COLUMN_ALERT`: Detects columns present in `TARGET_MART.<TGT>` (excluding SCD2 system columns `CUSTOMER_SK`, `EFFECTIVE_FROM`, `EFFECTIVE_TO`, `IS_CURRENT`, `IS_DELETED`, `ROW_HASH`) that no longer exist in `SOURCE_ERP.<SRC>`. Logs `ALERT_ONLY` (never drops data!).
  3. `TYPE_CHANGE_ALERT`: Detects columns where full type definition changed between source and target. Logs `ALERT_ONLY`.
- **Metadata & Alerting**:
  - Computes `SHA2` hash of current source column definitions and updates `PIPELINE_TABLE_REGISTRY.last_ddl_sync_ts = CURRENT_TIMESTAMP()` and `ddl_sync_hash`.
  - Reads enabled `SCHEMA_DRIFT` recipients from `OPENFLOW_CTL.ALERT_CONFIG` and sends notification via `SYSTEM$SEND_EMAIL` (wrapping notification in inner `BEGIN ... EXCEPTION` so email delivery issues do not roll back schema sync).
  - Full `EXCEPTION WHEN OTHER` handler logging `FAILED` to `PIPELINE_RUN_AUDIT` and re-raising.

### 4.2 `OPENFLOW_CTL.SP_SYNC_ALL_REGISTERED_DRIFT()` (`step_08`)
- `EXECUTE AS CALLER`; iterates active physical-target rows in `OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY` (`load_strategy = 'SCD2_STREAM'`) and invokes `SP_SYNC_SCHEMA_DRIFT`.

### 4.3 `OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS()` (`step_09`)
- **Execution Mode**: `EXECUTE AS CALLER`
- **Single Timestamp**: Captures `v_now TIMESTAMP_LTZ := CURRENT_TIMESTAMP();` once at transaction start so `effective_to` of expired rows equals `effective_from` of new rows (zero microsecond skew).
- **Dynamic Column Propagation**: Queries `INFORMATION_SCHEMA.COLUMNS` for shared non-system columns between `SOURCE_ERP.CUSTOMERS` and `TARGET_MART.DIM_CUSTOMERS_SCD2` (including any drifted columns like `LOYALTY_SCORE` added by `SP_SYNC_SCHEMA_DRIFT`), constructing double-quoted column lists and `IS DISTINCT FROM` change-detection predicates dynamically!
- **Complete CDC Handling (Single Transaction)**:
  1. Materialize `SOURCE_ERP.STR_CUSTOMERS` into a `CREATE TEMPORARY TABLE tmp_str_customers` inside `BEGIN TRANSACTION` so the stream offset is consumed atomically once.
  2. **Hard `DELETE` Expiration**: For rows where `METADATA$ACTION = 'DELETE' AND METADATA$ISUPDATE = FALSE`, expire current row (`effective_to = :v_now, is_current = FALSE, is_deleted = TRUE`).
  3. **`UPDATE` Expiration (with `IS DISTINCT FROM`)**: For rows where `METADATA$ACTION = 'INSERT'` matching an existing `is_current = TRUE` row AND at least one shared business column `IS DISTINCT FROM` target, expire current row (`effective_to = :v_now, is_current = FALSE`).
  4. **`INSERT` New / Changed Versions**: Insert rows from `tmp_str_customers` where `METADATA$ACTION = 'INSERT'` AND (no current row exists in target OR the row was just expired in step 3), populating ALL shared columns (including drifted columns!), `effective_from = :v_now`, `effective_to = TO_TIMESTAMP_LTZ('9999-12-31 23:59:59')`, `is_current = TRUE`, `is_deleted = FALSE`.
  5. Log `SUCCESS` + exact `rows_processed` to `OPENFLOW_CTL.PIPELINE_RUN_AUDIT` and `COMMIT`.
  6. `EXCEPTION WHEN OTHER`: `ROLLBACK`, log `FAILED` + `:SQLERRM`, `RAISE`.
- **Idempotent Initial Load**: At the bottom of `step_09`, seed any pre-existing `SOURCE_ERP.CUSTOMERS` not yet in `TARGET_MART.DIM_CUSTOMERS_SCD2` using `WHERE NOT EXISTS`.

---

## 5. Cortex AI Enrichment & Search (`step_12_cortex_ai_enrichment.sql`)

### 5.1 Tables (`COCO_DB.AI_OPS`)
- **`AI_OPS.AI_CUSTOMER_INTELLIGENCE`**:
  - `customer_id NUMBER PRIMARY KEY`, `customer_name VARCHAR(150)`, `tier VARCHAR(50)`, `region_name VARCHAR(100)`, `total_orders NUMBER`, `lifetime_revenue NUMBER(14,2)`, `delayed_shipments NUMBER`, `recommended_tier VARCHAR(64)` (via `SNOWFLAKE.CORTEX.CLASSIFY_TEXT`), `risk_level VARCHAR(32)` (via `SNOWFLAKE.CORTEX.CLASSIFY_TEXT`), `executive_brief VARCHAR(4000)` (via `SNOWFLAKE.CORTEX.COMPLETE('llama3.1-70b', ...)`), `next_best_action VARCHAR(2000)`, `enriched_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()`.
- **`AI_OPS.AI_ORDER_RISK_CLASSIFICATION`**:
  - `order_id NUMBER PRIMARY KEY`, `customer_id NUMBER`, `order_status VARCHAR(50)`, `total_amount NUMBER(14,2)`, `shipment_status VARCHAR(50)`, `days_to_ship NUMBER`, `risk_category VARCHAR(64)` (`['ON_TRACK', 'FULFILLMENT_DELAY_RISK', 'HIGH_VALUE_AT_RISK', 'CANCELLATION_RISK']` via `SNOWFLAKE.CORTEX.CLASSIFY_TEXT`), `classified_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()`.
- **`AI_OPS.AI_CATALOG_EMBEDDINGS`**:
  - `doc_id VARCHAR(128) PRIMARY KEY`, `entity_type VARCHAR(32)` (`'PRODUCT'`, `'CUSTOMER'`, `'ORDER'`), `entity_id NUMBER`, `title VARCHAR(256)`, `search_text VARCHAR(4000)`, `region_name VARCHAR(100)`, `category_or_tier VARCHAR(100)`, `embedding VECTOR(FLOAT, 768)` (via `SNOWFLAKE.CORTEX.EMBED_TEXT_768('snowflake-arctic-embed-m-v1.5', search_text)`), `updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()`.

### 5.2 Cortex Search Service (`TARGET_MART.COCO_CATALOG_SEARCH_SVC`)
```sql
CREATE CORTEX SEARCH SERVICE IF NOT EXISTS COCO_DB.TARGET_MART.COCO_CATALOG_SEARCH_SVC
  ON search_text
  ATTRIBUTES entity_type, title, region_name, category_or_tier
  WAREHOUSE = COMPUTE_WH
  TARGET_LAG = '15 minutes'
AS (
  SELECT doc_id, entity_type, entity_id, title, search_text, region_name, category_or_tier
  FROM COCO_DB.AI_OPS.AI_CATALOG_EMBEDDINGS
);
```

### 5.3 Orchestration Procedure: `AI_OPS.SP_RUN_CORTEX_ENRICHMENT()`
- `EXECUTE AS CALLER`; idempotently `MERGE`s updates into `AI_CUSTOMER_INTELLIGENCE`, `AI_ORDER_RISK_CLASSIFICATION`, and `AI_CATALOG_EMBEDDINGS`, logs run stats to `OPENFLOW_CTL.PIPELINE_RUN_AUDIT`.

---

## 6. Cortex ML Anomaly Detection & Forecasting (`step_13_ml_anomaly_and_forecasting.sql`)

### 6.1 Training/Scoring Views (`COCO_DB.AI_OPS`)
- `AI_OPS.VW_ML_DAILY_REVENUE`: Aggregates `TARGET_MART.DT_FACT_ORDERS` by `order_date::TIMESTAMP_NTZ AS ts`, `SUM(total_amount)::FLOAT AS daily_revenue`.
- `AI_OPS.VW_ML_DAILY_SHIPMENT_DELAYS`: Aggregates `TARGET_MART.DT_FACT_SHIPMENTS` by `shipped_date::TIMESTAMP_NTZ AS ts`, `AVG(days_to_ship)::FLOAT AS avg_days_to_ship`, `SUM(IFF(is_delayed, 1, 0))::FLOAT AS delayed_count`.
- `AI_OPS.VW_ML_DAILY_PRODUCT_DEMAND`: Aggregates `SOURCE_ERP.ORDER_ITEMS` + `ORDERS` by `order_date::TIMESTAMP_NTZ AS ts`, `product_id::VARCHAR AS series_id`, `SUM(quantity)::FLOAT AS daily_qty`.

### 6.2 ML Models & Output Tables (`COCO_DB.AI_OPS`)
1. `AI_OPS.ML_REVENUE_ANOMALY_MODEL` (`SNOWFLAKE.ML.ANOMALY_DETECTION`) → writes to `AI_OPS.ML_REVENUE_ANOMALIES` (`ts`, `y`, `forecast`, `lower_bound`, `upper_bound`, `is_anomaly`, `percentile`, `distance`, `detected_at`).
2. `AI_OPS.ML_SHIPMENT_DELAY_ANOMALY_MODEL` (`SNOWFLAKE.ML.ANOMALY_DETECTION`) → writes to `AI_OPS.ML_SHIPMENT_ANOMALIES`.
3. `AI_OPS.ML_REVENUE_FORECAST_MODEL` (`SNOWFLAKE.ML.FORECAST`, `FORECASTING_PERIODS => 30`) → writes to `AI_OPS.ML_REVENUE_FORECAST_30D` (`ts`, `forecast`, `lower_bound`, `upper_bound`, `generated_at`).
4. `AI_OPS.ML_DEMAND_FORECAST_MODEL` (`SNOWFLAKE.ML.FORECAST`, multi-series on `series_id`, `FORECASTING_PERIODS => 30`) → writes to `AI_OPS.ML_DEMAND_FORECAST_30D` (`series_id`, `ts`, `forecast`, `lower_bound`, `upper_bound`, `generated_at`).

### 6.3 Orchestration Procedure: `AI_OPS.SP_RUN_ML_ANOMALY_AND_FORECAST()`
- `EXECUTE AS CALLER`; trains/refreshes models when sufficient history exists (gracefully skips with `WARNING` audit entry if `< 14` days of data), populates output tables, and logs to `OPENFLOW_CTL.PIPELINE_RUN_AUDIT`.

---

## 7. Data Quality DMFs & Observability (`step_14_data_quality_dmf_and_observability.sql`)

- **Event Table**: `CREATE EVENT TABLE IF NOT EXISTS COCO_DB.AI_OPS.COCO_EVENT_TABLE;` (account attachment documented in `step_00_admin_bootstrap.sql`).
- **Custom DMF**: `AI_OPS.DMF_SCD2_SINGLE_CURRENT_ROW(arg_t TABLE(customer_id NUMBER, is_current BOOLEAN)) RETURNS NUMBER` — returns count of `customer_id`s having `> 1` row with `is_current = TRUE` (0 = healthy).
- **System DMFs Attached** (`DATA_METRIC_SCHEDULE = 'USING CRON 0 * * * * UTC'`):
  - `TARGET_MART.DIM_CUSTOMERS_SCD2`: `SNOWFLAKE.CORE.NULL_COUNT` on `(customer_id)`, `AI_OPS.DMF_SCD2_SINGLE_CURRENT_ROW` on `(customer_id, is_current)`, `SNOWFLAKE.CORE.FRESHNESS` on `(effective_from)`.
  - `TARGET_MART.DT_FACT_ORDERS`: `SNOWFLAKE.CORE.DUPLICATE_COUNT` on `(order_id)`, `SNOWFLAKE.CORE.NULL_COUNT` on `(customer_id)`.
  - `TARGET_MART.DT_INVENTORY_HEALTH`: `SNOWFLAKE.CORE.NULL_COUNT` on `(product_id)`.
- **Observability Log & Procedure**: `AI_OPS.DQ_OBSERVABILITY_LOG` + `AI_OPS.SP_RUN_DQ_OBSERVABILITY_SUMMARY()` (evaluates DQ metrics & logs summary to `DQ_OBSERVABILITY_LOG` and `PIPELINE_RUN_AUDIT`).
- **Snowflake Alerts (4)** in `AI_OPS` (reading recipients from `OPENFLOW_CTL.ALERT_CONFIG`, using `COCO_EMAIL_INT` / `COCO_WEBHOOK_INT`):
  1. `AI_OPS.ALT_PIPELINE_FAILURE` (fires on `status = 'FAILED'` in `PIPELINE_RUN_AUDIT` within last 15 min)
  2. `AI_OPS.ALT_SCHEMA_DRIFT_BREAKING` (fires on `DROP_COLUMN_ALERT` or `TYPE_CHANGE_ALERT` in `SCHEMA_DRIFT_AUDIT_LOG`)
  3. `AI_OPS.ALT_REVENUE_ANOMALY` (fires on `is_anomaly = TRUE` in `ML_REVENUE_ANOMALIES`)
  4. `AI_OPS.ALT_DQ_BREACH` (fires on `AI_OPS.DMF_SCD2_SINGLE_CURRENT_ROW > 0` or `DQ_OBSERVABILITY_LOG.breach_count > 0`)

---

## 8. Cortex Analyst Semantic Model & Streamlit Control Tower

### 8.1 Semantic Model (`semantic_models/coco_erp_semantic_model.yaml`)
- `name: coco_erp_analytics`
- Logical tables mapped to `COCO_DB.TARGET_MART`:
  - `orders` (`DT_FACT_ORDERS`) — measures: `total_revenue`, `order_count`, `avg_order_value`, `total_units`; dimensions: `order_status`, `customer_tier`, `region_name`, `country_code`; time_dimension: `order_date`.
  - `customers` (`DT_DIM_CUSTOMERS_SCD2`) — dimensions: `customer_name`, `tier`, `region_name`, `country_code`, `is_current`, `is_deleted`.
  - `products` (`DT_DIM_PRODUCTS`) — dimensions: `product_name`, `category_name`, `supplier_name`; measures: `avg_unit_price`.
  - `shipments` (`DT_FACT_SHIPMENTS`) — measures: `shipment_count`, `avg_days_to_ship`, `delayed_shipment_count`; dimensions: `carrier`, `shipment_status`, `warehouse_name`, `is_delayed`; time_dimension: `shipped_date`.
  - `inventory` (`DT_INVENTORY_HEALTH`) — measures: `total_qty_on_hand`, `total_inventory_value`; dimensions: `stock_status`, `warehouse_name`, `category_name`.
- Relationships defined across `orders -> customers`, `shipments -> orders`, `inventory -> products`.
- Includes 5+ `verified_queries` (including *"Which region had the highest Enterprise revenue last month?"*).

### 8.2 Streamlit in Snowflake AI Control Tower (`app/streamlit_control_tower.py`)
- Uses `snowflake.snowpark.context.get_active_session()` (with graceful local fallback message).
- **5 Tabs**:
  1. **Pipeline Health & DQ**: KPI cards from `PIPELINE_RUN_AUDIT`, `DQ_OBSERVABILITY_LOG`, Dynamic Table refresh status (`INFORMATION_SCHEMA.DYNAMIC_TABLES`), and Task run history.
  2. **SCD2 History Explorer**: Customer selector querying `TARGET_MART.DT_DIM_CUSTOMERS_SCD2` showing full version timeline (`effective_from`, `effective_to`, `is_current`, `is_deleted`).
  3. **Schema Drift & Registry**: Live view of `OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY` and `OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG` with filter by `change_type`.
  4. **Cortex ML Anomalies & Forecasts**: Interactive Altair/Streamlit charts of `AI_OPS.ML_REVENUE_ANOMALIES`, `AI_OPS.ML_SHIPMENT_ANOMALIES`, `AI_OPS.ML_REVENUE_FORECAST_30D`, and `AI_OPS.ML_DEMAND_FORECAST_30D`.
  5. **Cortex AI Assistant**: Natural-language Q&A powered by `SNOWFLAKE.CORTEX.COMPLETE` grounded on `TARGET_MART.COCO_CATALOG_SEARCH_SVC` (RAG) and `AI_OPS.AI_CUSTOMER_INTELLIGENCE`, plus parameterized SQL query safety (zero raw f-string SQL injection!).
