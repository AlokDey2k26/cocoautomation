-- ============================================================================
-- STEP 07: Target Data Mart (SCD Type 2 Dimensions & Fact) + Registry
-- ============================================================================
USE DATABASE COCO_DB;

CREATE OR REPLACE TABLE TARGET_MART.DIM_CUSTOMERS_SCD2 (
  customer_sk NUMBER AUTOINCREMENT PRIMARY KEY,
  customer_id NUMBER,
  customer_name VARCHAR(150),
  email VARCHAR(150),
  region_id NUMBER,
  tier VARCHAR(50),
  effective_from TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  effective_to TIMESTAMP_LTZ DEFAULT TO_TIMESTAMP_LTZ('9999-12-31 23:59:59'),
  is_current BOOLEAN DEFAULT TRUE
);

CREATE OR REPLACE TABLE TARGET_MART.FACT_ORDERS (
  order_id NUMBER PRIMARY KEY,
  customer_id NUMBER,
  order_date DATE,
  order_status VARCHAR(50),
  total_amount NUMBER(14,2),
  loaded_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

INSERT INTO OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY (source_table_name, target_table_name)
VALUES
  ('CUSTOMERS', 'DIM_CUSTOMERS_SCD2'),
  ('ORDERS', 'FACT_ORDERS');
