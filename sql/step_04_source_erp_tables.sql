-- ============================================================================
-- STEP 04: 10 Normalized Source ERP Tables
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA SOURCE_ERP;

-- 1. Regions
CREATE OR REPLACE TABLE REGIONS (
  region_id NUMBER PRIMARY KEY,
  region_name VARCHAR(100),
  country_code VARCHAR(10),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 2. Customers
CREATE OR REPLACE TABLE CUSTOMERS (
  customer_id NUMBER PRIMARY KEY,
  customer_name VARCHAR(150),
  email VARCHAR(150),
  region_id NUMBER REFERENCES REGIONS(region_id),
  tier VARCHAR(50),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 3. Suppliers
CREATE OR REPLACE TABLE SUPPLIERS (
  supplier_id NUMBER PRIMARY KEY,
  supplier_name VARCHAR(150),
  contact_email VARCHAR(150),
  region_id NUMBER REFERENCES REGIONS(region_id),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 4. Product Categories
CREATE OR REPLACE TABLE PRODUCT_CATEGORIES (
  category_id NUMBER PRIMARY KEY,
  category_name VARCHAR(100),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 5. Products
CREATE OR REPLACE TABLE PRODUCTS (
  product_id NUMBER PRIMARY KEY,
  product_name VARCHAR(150),
  category_id NUMBER REFERENCES PRODUCT_CATEGORIES(category_id),
  supplier_id NUMBER REFERENCES SUPPLIERS(supplier_id),
  unit_price NUMBER(12,2),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 6. Warehouses
CREATE OR REPLACE TABLE WAREHOUSES (
  warehouse_id NUMBER PRIMARY KEY,
  warehouse_name VARCHAR(100),
  region_id NUMBER REFERENCES REGIONS(region_id),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 7. Inventory
CREATE OR REPLACE TABLE INVENTORY (
  inventory_id NUMBER PRIMARY KEY,
  warehouse_id NUMBER REFERENCES WAREHOUSES(warehouse_id),
  product_id NUMBER REFERENCES PRODUCTS(product_id),
  qty_on_hand NUMBER,
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 8. Orders
CREATE OR REPLACE TABLE ORDERS (
  order_id NUMBER PRIMARY KEY,
  customer_id NUMBER REFERENCES CUSTOMERS(customer_id),
  order_date DATE,
  order_status VARCHAR(50),
  total_amount NUMBER(14,2),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 9. Order Items
CREATE OR REPLACE TABLE ORDER_ITEMS (
  order_item_id NUMBER PRIMARY KEY,
  order_id NUMBER REFERENCES ORDERS(order_id),
  product_id NUMBER REFERENCES PRODUCTS(product_id),
  quantity NUMBER,
  line_total NUMBER(14,2),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 10. Shipments
CREATE OR REPLACE TABLE SHIPMENTS (
  shipment_id NUMBER PRIMARY KEY,
  order_id NUMBER REFERENCES ORDERS(order_id),
  warehouse_id NUMBER REFERENCES WAREHOUSES(warehouse_id),
  shipped_date DATE,
  carrier VARCHAR(100),
  shipment_status VARCHAR(50),
  updated_at TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);
