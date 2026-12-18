-- ============================================================================
-- STEP 07: Target Data Mart (Curated SCD2/Fact, 5 Dynamic Tables, Registry)
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA TARGET_MART;

-- ----------------------------------------------------------------------------
-- 1. Physical Curated Tables (Non-Destructive)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 (
  customer_sk    NUMBER AUTOINCREMENT PRIMARY KEY,
  customer_id    NUMBER NOT NULL,
  customer_name  VARCHAR(150),
  email          VARCHAR(150),
  region_id      NUMBER,
  tier           VARCHAR(50),
  updated_at     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  is_deleted     BOOLEAN       DEFAULT FALSE,
  effective_from TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  effective_to   TIMESTAMP_LTZ DEFAULT TO_TIMESTAMP_LTZ('9999-12-31 23:59:59'),
  is_current     BOOLEAN       DEFAULT TRUE,
  row_hash       VARCHAR(64)
)
  CHANGE_TRACKING = TRUE;

-- Non-destructive V1 -> V2 column upgrades on existing deployments
ALTER TABLE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
ALTER TABLE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  ADD COLUMN IF NOT EXISTS is_deleted BOOLEAN DEFAULT FALSE;
ALTER TABLE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  ADD COLUMN IF NOT EXISTS row_hash VARCHAR(64);
ALTER TABLE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  SET CHANGE_TRACKING = TRUE;

CREATE TABLE IF NOT EXISTS COCO_DB.TARGET_MART.FACT_ORDERS (
  order_id     NUMBER PRIMARY KEY,
  customer_id  NUMBER,
  order_date   DATE,
  order_status VARCHAR(50),
  total_amount NUMBER(14, 2),
  loaded_at    TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- ----------------------------------------------------------------------------
-- 2. Five Snowflake Dynamic Tables Covering All 10 Source ERP Tables
-- ----------------------------------------------------------------------------

-- DT 1: Curated SCD2 Customers enriched with Regions
CREATE DYNAMIC TABLE IF NOT EXISTS COCO_DB.TARGET_MART.DT_DIM_CUSTOMERS_SCD2
  TARGET_LAG = '5 minutes'
  WAREHOUSE = COCO_ETL_WH
AS
SELECT
  c.customer_sk,
  c.customer_id,
  c.customer_name,
  c.email,
  c.region_id,
  r.region_name,
  r.country_code,
  c.tier,
  c.is_deleted,
  c.effective_from,
  c.effective_to,
  c.is_current
FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2 AS c
LEFT JOIN COCO_DB.SOURCE_ERP.REGIONS AS r
  ON c.region_id = r.region_id;

-- DT 2: Enriched Orders Fact (ORDERS + ORDER_ITEMS + CUSTOMERS + REGIONS)
CREATE DYNAMIC TABLE IF NOT EXISTS COCO_DB.TARGET_MART.DT_FACT_ORDERS
  TARGET_LAG = '5 minutes'
  WAREHOUSE = COCO_ETL_WH
AS
WITH order_item_agg AS (
  SELECT
    order_id,
    COUNT(order_item_id) AS item_line_count,
    COALESCE(SUM(quantity), 0) AS total_units
  FROM COCO_DB.SOURCE_ERP.ORDER_ITEMS
  GROUP BY order_id
)
SELECT
  o.order_id,
  o.customer_id,
  c.customer_name,
  c.tier AS customer_tier,
  c.region_id,
  r.region_name,
  r.country_code,
  o.order_date,
  o.order_status,
  o.total_amount,
  COALESCE(oi.item_line_count, 0) AS item_line_count,
  COALESCE(oi.total_units, 0) AS total_units,
  o.updated_at
FROM COCO_DB.SOURCE_ERP.ORDERS AS o
LEFT JOIN order_item_agg AS oi
  ON o.order_id = oi.order_id
LEFT JOIN COCO_DB.SOURCE_ERP.CUSTOMERS AS c
  ON o.customer_id = c.customer_id
LEFT JOIN COCO_DB.SOURCE_ERP.REGIONS AS r
  ON c.region_id = r.region_id;

-- DT 3: Enriched Products Dimension (PRODUCTS + PRODUCT_CATEGORIES + SUPPLIERS + REGIONS)
CREATE DYNAMIC TABLE IF NOT EXISTS COCO_DB.TARGET_MART.DT_DIM_PRODUCTS
  TARGET_LAG = '15 minutes'
  WAREHOUSE = COCO_ETL_WH
AS
SELECT
  p.product_id,
  p.product_name,
  p.category_id,
  pc.category_name,
  p.supplier_id,
  s.supplier_name,
  r.region_name AS supplier_region,
  p.unit_price,
  p.updated_at
FROM COCO_DB.SOURCE_ERP.PRODUCTS AS p
LEFT JOIN COCO_DB.SOURCE_ERP.PRODUCT_CATEGORIES AS pc
  ON p.category_id = pc.category_id
LEFT JOIN COCO_DB.SOURCE_ERP.SUPPLIERS AS s
  ON p.supplier_id = s.supplier_id
LEFT JOIN COCO_DB.SOURCE_ERP.REGIONS AS r
  ON s.region_id = r.region_id;

-- DT 4: Enriched Shipments Fact (SHIPMENTS + ORDERS + WAREHOUSES + REGIONS)
CREATE DYNAMIC TABLE IF NOT EXISTS COCO_DB.TARGET_MART.DT_FACT_SHIPMENTS
  TARGET_LAG = '5 minutes'
  WAREHOUSE = COCO_ETL_WH
AS
SELECT
  sh.shipment_id,
  sh.order_id,
  o.customer_id,
  sh.warehouse_id,
  w.warehouse_name,
  r.region_name AS warehouse_region,
  o.order_date,
  sh.shipped_date,
  sh.carrier,
  sh.shipment_status,
  DATEDIFF('day', o.order_date, sh.shipped_date) AS days_to_ship,
  CASE
    WHEN DATEDIFF('day', o.order_date, sh.shipped_date) > 3 OR sh.shipment_status = 'DELAYED' THEN TRUE
    ELSE FALSE
  END AS is_delayed,
  sh.updated_at
FROM COCO_DB.SOURCE_ERP.SHIPMENTS AS sh
LEFT JOIN COCO_DB.SOURCE_ERP.ORDERS AS o
  ON sh.order_id = o.order_id
LEFT JOIN COCO_DB.SOURCE_ERP.WAREHOUSES AS w
  ON sh.warehouse_id = w.warehouse_id
LEFT JOIN COCO_DB.SOURCE_ERP.REGIONS AS r
  ON w.region_id = r.region_id;

-- DT 5: Inventory Health Mart (INVENTORY + PRODUCTS + PRODUCT_CATEGORIES + WAREHOUSES + REGIONS)
CREATE DYNAMIC TABLE IF NOT EXISTS COCO_DB.TARGET_MART.DT_INVENTORY_HEALTH
  TARGET_LAG = '15 minutes'
  WAREHOUSE = COCO_ETL_WH
AS
SELECT
  i.inventory_id,
  i.warehouse_id,
  w.warehouse_name,
  r.region_name AS warehouse_region,
  i.product_id,
  p.product_name,
  pc.category_name,
  i.qty_on_hand,
  p.unit_price,
  (i.qty_on_hand * p.unit_price)::NUMBER(16, 2) AS inventory_value,
  CASE
    WHEN i.qty_on_hand < 25 THEN 'CRITICAL'
    WHEN i.qty_on_hand < 100 THEN 'LOW'
    WHEN i.qty_on_hand <= 1000 THEN 'HEALTHY'
    ELSE 'OVERSTOCK'
  END AS stock_status,
  i.updated_at
FROM COCO_DB.SOURCE_ERP.INVENTORY AS i
LEFT JOIN COCO_DB.SOURCE_ERP.PRODUCTS AS p
  ON i.product_id = p.product_id
LEFT JOIN COCO_DB.SOURCE_ERP.PRODUCT_CATEGORIES AS pc
  ON p.category_id = pc.category_id
LEFT JOIN COCO_DB.SOURCE_ERP.WAREHOUSES AS w
  ON i.warehouse_id = w.warehouse_id
LEFT JOIN COCO_DB.SOURCE_ERP.REGIONS AS r
  ON w.region_id = r.region_id;

-- ----------------------------------------------------------------------------
-- 3. Idempotent Pipeline Table Registry Population
-- ----------------------------------------------------------------------------
MERGE INTO COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY AS tgt
USING (
  SELECT
    column1 AS source_schema,
    column2 AS source_table_name,
    column3 AS target_schema,
    column4 AS target_table_name,
    column5 AS load_strategy,
    column6 AS business_key_cols,
    column7 AS tracked_cols,
    column8 AS is_active
  FROM VALUES
    ('SOURCE_ERP', 'CUSTOMERS', 'TARGET_MART', 'DIM_CUSTOMERS_SCD2', 'SCD2_STREAM', 'CUSTOMER_ID', 'CUSTOMER_NAME,EMAIL,REGION_ID,TIER', TRUE),
    ('SOURCE_ERP', 'ORDERS', 'TARGET_MART', 'DT_FACT_ORDERS', 'DYNAMIC_TABLE', 'ORDER_ID', 'CUSTOMER_ID,ORDER_DATE,ORDER_STATUS,TOTAL_AMOUNT', TRUE),
    ('SOURCE_ERP', 'PRODUCTS', 'TARGET_MART', 'DT_DIM_PRODUCTS', 'DYNAMIC_TABLE', 'PRODUCT_ID', 'PRODUCT_NAME,CATEGORY_ID,SUPPLIER_ID,UNIT_PRICE', TRUE),
    ('SOURCE_ERP', 'SHIPMENTS', 'TARGET_MART', 'DT_FACT_SHIPMENTS', 'DYNAMIC_TABLE', 'SHIPMENT_ID', 'ORDER_ID,WAREHOUSE_ID,SHIPPED_DATE,CARRIER,SHIPMENT_STATUS', TRUE),
    ('SOURCE_ERP', 'INVENTORY', 'TARGET_MART', 'DT_INVENTORY_HEALTH', 'DYNAMIC_TABLE', 'INVENTORY_ID', 'WAREHOUSE_ID,PRODUCT_ID,QTY_ON_HAND', TRUE)
) AS src
  ON tgt.source_schema = src.source_schema
  AND tgt.source_table_name = src.source_table_name
  AND tgt.target_schema = src.target_schema
  AND tgt.target_table_name = src.target_table_name
WHEN MATCHED THEN
  UPDATE SET
    tgt.load_strategy = src.load_strategy,
    tgt.business_key_cols = src.business_key_cols,
    tgt.tracked_cols = src.tracked_cols,
    tgt.is_active = src.is_active
WHEN NOT MATCHED THEN
  INSERT (
    source_schema,
    source_table_name,
    target_schema,
    target_table_name,
    load_strategy,
    business_key_cols,
    tracked_cols,
    is_active
  )
  VALUES (
    src.source_schema,
    src.source_table_name,
    src.target_schema,
    src.target_table_name,
    src.load_strategy,
    src.business_key_cols,
    src.tracked_cols,
    src.is_active
  );
