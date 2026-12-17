-- ============================================================================
-- STEP 05: Seed Sample Data for Source ERP Tables
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA SOURCE_ERP;

INSERT INTO REGIONS (region_id, region_name, country_code) VALUES
  (1, 'North America', 'CA'),
  (2, 'Europe', 'DE');

INSERT INTO CUSTOMERS (customer_id, customer_name, email, region_id, tier) VALUES
  (101, 'Maple Logistics', 'ops@maplelogistics.ca', 1, 'Enterprise'),
  (102, 'Nordic Retail', 'buying@nordicretail.de', 2, 'Mid-Market');

INSERT INTO SUPPLIERS (supplier_id, supplier_name, contact_email, region_id) VALUES
  (201, 'Global Parts Co', 'sales@globalparts.com', 1);

INSERT INTO PRODUCT_CATEGORIES (category_id, category_name) VALUES
  (10, 'Hardware'),
  (20, 'Accessories');

INSERT INTO PRODUCTS (product_id, product_name, category_id, supplier_id, unit_price) VALUES
  (1001, 'Barcode Scanner Pro', 10, 201, 249.99),
  (1002, 'Thermal Label Roll', 20, 201, 19.50);

INSERT INTO WAREHOUSES (warehouse_id, warehouse_name, region_id) VALUES
  (301, 'Toronto Hub', 1);

INSERT INTO INVENTORY (inventory_id, warehouse_id, product_id, qty_on_hand) VALUES
  (401, 301, 1001, 150),
  (402, 301, 1002, 1200);

INSERT INTO ORDERS (order_id, customer_id, order_date, order_status, total_amount) VALUES
  (5001, 101, CURRENT_DATE(), 'CONFIRMED', 519.48);

INSERT INTO ORDER_ITEMS (order_item_id, order_id, product_id, quantity, line_total) VALUES
  (6001, 5001, 1001, 2, 499.98),
  (6002, 5001, 1002, 1, 19.50);

INSERT INTO SHIPMENTS (shipment_id, order_id, warehouse_id, shipped_date, carrier, shipment_status) VALUES
  (7001, 5001, 301, CURRENT_DATE(), 'Purolator', 'IN_TRANSIT');
