mkdir -p sql

# Step 01: Database & Schemas
cat << 'EOF' > sql/step_01_database_and_schemas.sql
CREATE DATABASE IF NOT EXISTS COCO_DB;
USE DATABASE COCO_DB;

CREATE SCHEMA IF NOT EXISTS SOURCE_ERP;
CREATE SCHEMA IF NOT EXISTS TARGET_MART;
CREATE SCHEMA IF NOT EXISTS OPENFLOW_CTL;
EOF

# Step 02: Email Notification Integration
cat << 'EOF' > sql/step_02_notification_integration.sql
USE ROLE ACCOUNTADMIN;

CREATE OR REPLACE NOTIFICATION INTEGRATION COCO_EMAIL_INT
  TYPE = 'EMAIL'
  ENABLED = TRUE;
EOF

# Step 03: Control Plane & Audit Tables
cat << 'EOF' > sql/step_03_control_plane_tables.sql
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
EOF

# Step 04: 10 Normalized Source ERP Tables
cat << 'EOF' > sql/step_04_source_erp_tables.sql
USE DATABASE COCO_DB;
USE SCHEMA SOURCE_ERP;

CREATE OR REPLACE TABLE REGIONS (
  region_id NUMBER PRIMARY KEY,
  region_name VARCHAR(100),
  country_code VARCHAR(10),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE CUSTOMERS (
  customer_id NUMBER PRIMARY KEY,
  customer_name VARCHAR(150),
  email VARCHAR(150),
  region_id NUMBER REFERENCES REGIONS(region_id),
  tier VARCHAR(50),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE SUPPLIERS (
  supplier_id NUMBER PRIMARY KEY,
  supplier_name VARCHAR(150),
  contact_email VARCHAR(150),
  region_id NUMBER REFERENCES REGIONS(region_id),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE PRODUCT_CATEGORIES (
  category_id NUMBER PRIMARY KEY,
  category_name VARCHAR(100),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE PRODUCTS (
  product_id NUMBER PRIMARY KEY,
  product_name VARCHAR(150),
  category_id NUMBER REFERENCES PRODUCT_CATEGORIES(category_id),
  supplier_id NUMBER REFERENCES SUPPLIERS(supplier_id),
  unit_price NUMBER(12,2),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE WAREHOUSES (
  warehouse_id NUMBER PRIMARY KEY,
  warehouse_name VARCHAR(100),
  region_id NUMBER REFERENCES REGIONS(region_id),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE INVENTORY (
  inventory_id NUMBER PRIMARY KEY,
  warehouse_id NUMBER REFERENCES WAREHOUSES(warehouse_id),
  product_id NUMBER REFERENCES PRODUCTS(product_id),
  qty_on_hand NUMBER,
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE ORDERS (
  order_id NUMBER PRIMARY KEY,
  customer_id NUMBER REFERENCES CUSTOMERS(customer_id),
  order_date DATE,
  order_status VARCHAR(50),
  total_amount NUMBER(14,2),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE ORDER_ITEMS (
  order_item_id NUMBER PRIMARY KEY,
  order_id NUMBER REFERENCES ORDERS(order_id),
  product_id NUMBER REFERENCES PRODUCTS(product_id),
  quantity NUMBER,
  line_total NUMBER(14,2),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE SHIPMENTS (
  shipment_id NUMBER PRIMARY KEY,
  order_id NUMBER REFERENCES ORDERS(order_id),
  warehouse_id NUMBER REFERENCES WAREHOUSES(warehouse_id),
  shipped_date DATE,
  carrier VARCHAR(100),
  shipment_status VARCHAR(50),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);
EOF

# Step 05: Seed Sample Data
cat << 'EOF' > sql/step_05_source_seed_data.sql
USE DATABASE COCO_DB;
USE SCHEMA SOURCE_ERP;

INSERT INTO REGIONS (region_id, region_name, country_code) VALUES
  (1, 'North America', 'CA'), (2, 'Europe', 'DE');

INSERT INTO CUSTOMERS (customer_id, customer_name, email, region_id, tier) VALUES
  (101, 'Maple Logistics', 'ops@maplelogistics.ca', 1, 'Enterprise'),
  (102, 'Nordic Retail', 'buying@nordicretail.de', 2, 'Mid-Market');

INSERT INTO SUPPLIERS (supplier_id, supplier_name, contact_email, region_id) VALUES
  (201, 'Global Parts Co', 'sales@globalparts.com', 1);

INSERT INTO PRODUCT_CATEGORIES (category_id, category_name) VALUES
  (10, 'Hardware'), (20, 'Accessories');

INSERT INTO PRODUCTS (product_id, product_name, category_id, supplier_id, unit_price) VALUES
  (1001, 'Barcode Scanner Pro', 10, 201, 249.99),
  (1002, 'Thermal Label Roll', 20, 201, 19.50);

INSERT INTO WAREHOUSES (warehouse_id, warehouse_name, region_id) VALUES
  (301, 'Toronto Hub', 1);

INSERT INTO INVENTORY (inventory_id, warehouse_id, product_id, qty_on_hand) VALUES
  (401, 301, 1001, 150), (402, 301, 1002, 1200);

INSERT INTO ORDERS (order_id, customer_id, order_date, order_status, total_amount) VALUES
  (5001, 101, CURRENT_DATE(), 'CONFIRMED', 519.48);

INSERT INTO ORDER_ITEMS (order_item_id, order_id, product_id, quantity, line_total) VALUES
  (6001, 5001, 1001, 2, 499.98), (6002, 5001, 1002, 1, 19.50);

INSERT INTO SHIPMENTS (shipment_id, order_id, warehouse_id, shipped_date, carrier, shipment_status) VALUES
  (7001, 5001, 301, CURRENT_DATE(), 'Purolator', 'IN_TRANSIT');
EOF

# Step 06: CDC Streams
cat << 'EOF' > sql/step_06_cdc_streams.sql
USE DATABASE COCO_DB;
USE SCHEMA SOURCE_ERP;

CREATE OR REPLACE STREAM STR_CUSTOMERS ON TABLE CUSTOMERS;
CREATE OR REPLACE STREAM STR_PRODUCTS ON TABLE PRODUCTS;
CREATE OR REPLACE STREAM STR_ORDERS ON TABLE ORDERS;
EOF

# Step 07: Target Mart Tables (SCD Type 2 & Fact) + Registry
cat << 'EOF' > sql/step_07_target_mart_tables.sql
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
EOF

# Step 08: Schema Drift Detection Procedure
cat << 'EOF' > sql/step_08_schema_drift_procedure.sql
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

CREATE OR REPLACE PROCEDURE SP_SYNC_SCHEMA_DRIFT(SRC_TABLE VARCHAR, TGT_TABLE VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
  col_rec CURSOR FOR
    SELECT s.COLUMN_NAME, s.DATA_TYPE
    FROM INFORMATION_SCHEMA.COLUMNS s
    WHERE s.TABLE_SCHEMA = 'SOURCE_ERP'
      AND s.TABLE_NAME = UPPER(:SRC_TABLE)
      AND NOT EXISTS (
        SELECT 1 FROM INFORMATION_SCHEMA.COLUMNS t
        WHERE t.TABLE_SCHEMA = 'TARGET_MART'
          AND t.TABLE_NAME = UPPER(:TGT_TABLE)
          AND t.COLUMN_NAME = s.COLUMN_NAME
      );
  v_col VARCHAR;
  v_type VARCHAR;
  v_alter_sql VARCHAR;
  v_changes NUMBER DEFAULT 0;
BEGIN
  OPEN col_rec;
  FOR rec IN col_rec DO
    v_col := rec.COLUMN_NAME;
    v_type := rec.DATA_TYPE;
    v_alter_sql := 'ALTER TABLE COCO_DB.TARGET_MART.' || :TGT_TABLE || ' ADD COLUMN ' || v_col || ' ' || v_type;
    EXECUTE IMMEDIATE :v_alter_sql;

    INSERT INTO OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG (target_table_name, change_type, old_col_definition, new_col_definition)
    VALUES (:TGT_TABLE, 'ADD_COLUMN', NULL, v_col || ' ' || v_type);

    v_changes := v_changes + 1;
  END FOR;
  CLOSE col_rec;

  RETURN 'Schema drift check complete. Columns added: ' || v_changes;
END;
$$;
EOF

# Step 09: SCD Type 2 Merge Procedure
cat << 'EOF' > sql/step_09_scd2_merge_procedure.sql
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

CREATE OR REPLACE PROCEDURE SP_MERGE_DIM_CUSTOMERS()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
BEGIN
  UPDATE TARGET_MART.DIM_CUSTOMERS_SCD2 tgt
  SET effective_to = CURRENT_TIMESTAMP(),
      is_current = FALSE
  FROM SOURCE_ERP.STR_CUSTOMERS src
  WHERE tgt.customer_id = src.customer_id
    AND tgt.is_current = TRUE
    AND src.METADATA$ACTION = 'INSERT';

  INSERT INTO TARGET_MART.DIM_CUSTOMERS_SCD2 (customer_id, customer_name, email, region_id, tier)
  SELECT customer_id, customer_name, email, region_id, tier
  FROM SOURCE_ERP.STR_CUSTOMERS
  WHERE METADATA$ACTION = 'INSERT';

  INSERT INTO OPENFLOW_CTL.PIPELINE_RUN_AUDIT (task_name, status, rows_processed, status_details)
  VALUES ('TSK_MERGE_DIM_CUSTOMERS', 'SUCCESS', SQLROWCOUNT, 'SCD2 merge completed');

  RETURN 'SCD2 Merge Complete';
END;
$$;
EOF

# Step 10: Automated Snowflake Task
cat << 'EOF' > sql/step_10_automated_tasks.sql
USE DATABASE COCO_DB;
USE SCHEMA OPENFLOW_CTL;

CREATE OR REPLACE TASK TSK_MERGE_DIM_CUSTOMERS
  WAREHOUSE = COMPUTE_WH
  SCHEDULE = '5 MINUTE'
  WHEN SYSTEM$STREAM_HAS_DATA('COCO_DB.SOURCE_ERP.STR_CUSTOMERS')
AS
  CALL COCO_DB.OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS();

ALTER TASK TSK_MERGE_DIM_CUSTOMERS RESUME;
EOF

# Clean up any old placeholder file if present, then commit & push
rm -f sql/01_phase2_control_plane.sql
git add sql/
git commit -m "Add 10 modular step-by-step Snowflake SQL scripts"
git push origin main
