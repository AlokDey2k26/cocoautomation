-- ============================================================================
-- STEP 05: Idempotent Seed Data for All 10 Source ERP Tables (Dev / PR CI Only)
-- Excluded from production deploy.yml; safe to re-run without duplicates.
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA SOURCE_ERP;

-- 1. Regions (4 regions)
MERGE INTO COCO_DB.SOURCE_ERP.REGIONS AS tgt
USING (
  SELECT
    column1 AS region_id,
    column2 AS region_name,
    column3 AS country_code
  FROM VALUES
    (1, 'North America', 'CA'),
    (2, 'Europe', 'DE'),
    (3, 'United States', 'US'),
    (4, 'Asia-Pacific', 'JP')
) AS src
  ON tgt.region_id = src.region_id
WHEN NOT MATCHED THEN
  INSERT (region_id, region_name, country_code)
  VALUES (src.region_id, src.region_name, src.country_code);

-- 2. Customers (8 customers across regions and tiers; synthetic example.com emails)
MERGE INTO COCO_DB.SOURCE_ERP.CUSTOMERS AS tgt
USING (
  SELECT
    column1 AS customer_id,
    column2 AS customer_name,
    column3 AS email,
    column4 AS region_id,
    column5 AS tier
  FROM VALUES
    (101, 'Maple Logistics', 'ops@maplelogistics.example.com', 1, 'Enterprise'),
    (102, 'Nordic Retail', 'buying@nordicretail.example.com', 2, 'Mid-Market'),
    (103, 'Pacific Freight Corp', 'supply@pacificfreight.example.com', 3, 'Enterprise'),
    (104, 'Sakura Distribution', 'orders@sakuradist.example.com', 4, 'Enterprise'),
    (105, 'Great Lakes Supply', 'procurement@greatlakes.example.com', 1, 'Mid-Market'),
    (106, 'Alpine Commerce GmbH', 'logistics@alpinecommerce.example.com', 2, 'SMB'),
    (107, 'Heartland Retail Group', 'purchasing@heartlandretail.example.com', 3, 'Mid-Market'),
    (108, 'Harbor Goods Ltd', 'buyer@harborgoods.example.com', 4, 'SMB')
) AS src
  ON tgt.customer_id = src.customer_id
WHEN NOT MATCHED THEN
  INSERT (customer_id, customer_name, email, region_id, tier)
  VALUES (src.customer_id, src.customer_name, src.email, src.region_id, src.tier);

-- 3. Suppliers (4 suppliers)
MERGE INTO COCO_DB.SOURCE_ERP.SUPPLIERS AS tgt
USING (
  SELECT
    column1 AS supplier_id,
    column2 AS supplier_name,
    column3 AS contact_email,
    column4 AS region_id
  FROM VALUES
    (201, 'Global Parts Co', 'sales@globalparts.example.com', 1),
    (202, 'Rheinland Precision AG', 'orders@rheinlandprecision.example.com', 2),
    (203, 'Midwest Industrial Components', 'supply@midwestindustrial.example.com', 3),
    (204, 'Kansai Electronics KK', 'export@kansaielectronics.example.com', 4)
) AS src
  ON tgt.supplier_id = src.supplier_id
WHEN NOT MATCHED THEN
  INSERT (supplier_id, supplier_name, contact_email, region_id)
  VALUES (src.supplier_id, src.supplier_name, src.contact_email, src.region_id);

-- 4. Product Categories (4 categories)
MERGE INTO COCO_DB.SOURCE_ERP.PRODUCT_CATEGORIES AS tgt
USING (
  SELECT
    column1 AS category_id,
    column2 AS category_name
  FROM VALUES
    (10, 'Hardware'),
    (20, 'Accessories'),
    (30, 'Networking'),
    (40, 'Warehouse Automation')
) AS src
  ON tgt.category_id = src.category_id
WHEN NOT MATCHED THEN
  INSERT (category_id, category_name)
  VALUES (src.category_id, src.category_name);

-- 5. Products (8 products)
MERGE INTO COCO_DB.SOURCE_ERP.PRODUCTS AS tgt
USING (
  SELECT
    column1 AS product_id,
    column2 AS product_name,
    column3 AS category_id,
    column4 AS supplier_id,
    column5 AS unit_price
  FROM VALUES
    (1001, 'Barcode Scanner Pro', 10, 201, 249.99),
    (1002, 'Thermal Label Roll', 20, 201, 19.50),
    (1003, 'Industrial RFID Reader', 10, 202, 589.00),
    (1004, 'Rugged Handheld Terminal', 10, 204, 899.00),
    (1005, 'Protective Scanner Holster', 20, 203, 34.95),
    (1006, 'Warehouse Wi-Fi 6E Access Point', 30, 204, 429.00),
    (1007, 'Managed PoE Switch 24-Port', 30, 202, 649.50),
    (1008, 'Autonomous Pallet Sensor Kit', 40, 203, 1250.00)
) AS src
  ON tgt.product_id = src.product_id
WHEN NOT MATCHED THEN
  INSERT (product_id, product_name, category_id, supplier_id, unit_price)
  VALUES (src.product_id, src.product_name, src.category_id, src.supplier_id, src.unit_price);

-- 6. Warehouses (4 regional warehouses)
MERGE INTO COCO_DB.SOURCE_ERP.WAREHOUSES AS tgt
USING (
  SELECT
    column1 AS warehouse_id,
    column2 AS warehouse_name,
    column3 AS region_id
  FROM VALUES
    (301, 'Toronto Hub', 1),
    (302, 'Frankfurt Fulfillment Center', 2),
    (303, 'Chicago Distribution Hub', 3),
    (304, 'Tokyo Bay Logistics Center', 4)
) AS src
  ON tgt.warehouse_id = src.warehouse_id
WHEN NOT MATCHED THEN
  INSERT (warehouse_id, warehouse_name, region_id)
  VALUES (src.warehouse_id, src.warehouse_name, src.region_id);

-- 7. Inventory (12 rows spanning CRITICAL, LOW, HEALTHY, and OVERSTOCK bands)
MERGE INTO COCO_DB.SOURCE_ERP.INVENTORY AS tgt
USING (
  SELECT
    column1 AS inventory_id,
    column2 AS warehouse_id,
    column3 AS product_id,
    column4 AS qty_on_hand
  FROM VALUES
    (401, 301, 1001, 150),
    (402, 301, 1002, 1200),
    (403, 301, 1008, 12),
    (404, 302, 1003, 65),
    (405, 302, 1007, 40),
    (406, 302, 1002, 1450),
    (407, 303, 1004, 18),
    (408, 303, 1005, 420),
    (409, 303, 1008, 85),
    (410, 304, 1006, 210),
    (411, 304, 1004, 22),
    (412, 304, 1001, 310)
) AS src
  ON tgt.inventory_id = src.inventory_id
WHEN NOT MATCHED THEN
  INSERT (inventory_id, warehouse_id, product_id, qty_on_hand)
  VALUES (src.inventory_id, src.warehouse_id, src.product_id, src.qty_on_hand);

-- 8. Orders (46 historical orders spanning 45 days for ML Anomaly Detection & 30d Forecasting)
MERGE INTO COCO_DB.SOURCE_ERP.ORDERS AS tgt
USING (
  WITH seq AS (
    SELECT
      ROW_NUMBER() OVER (ORDER BY SEQ4()) AS n
    FROM TABLE(GENERATOR(ROWCOUNT => 46))
  ),
  order_plan AS (
    SELECT
      5000 + n AS order_id,
      101 + MOD(n - 1, 8) AS customer_id,
      DATEADD('day', -(46 - n), CURRENT_DATE()) AS order_date,
      CASE
        WHEN n >= 45 THEN 'CONFIRMED'
        WHEN n >= 42 THEN 'IN_TRANSIT'
        WHEN MOD(n, 7) = 0 THEN 'DELAYED'
        ELSE 'DELIVERED'
      END AS order_status,
      1001 + MOD(n - 1, 8) AS prod_a,
      1001 + MOD(n + 2, 8) AS prod_b,
      -- Inject two realistic demand/revenue anomalies on days 15 and 38
      CASE
        WHEN n IN (15, 38) THEN 18
        ELSE 2 + MOD(n, 4)
      END AS qty_a,
      1 + MOD(n, 3) AS qty_b
    FROM seq
  )
  SELECT
    op.order_id,
    op.customer_id,
    op.order_date,
    op.order_status,
    ROUND((op.qty_a * pa.unit_price) + (op.qty_b * pb.unit_price), 2)::NUMBER(14, 2) AS total_amount
  FROM order_plan AS op
  INNER JOIN COCO_DB.SOURCE_ERP.PRODUCTS AS pa
    ON op.prod_a = pa.product_id
  INNER JOIN COCO_DB.SOURCE_ERP.PRODUCTS AS pb
    ON op.prod_b = pb.product_id
) AS src
  ON tgt.order_id = src.order_id
WHEN NOT MATCHED THEN
  INSERT (order_id, customer_id, order_date, order_status, total_amount)
  VALUES (src.order_id, src.customer_id, src.order_date, src.order_status, src.total_amount);

-- 9. Order Items (92 line items matching the 46 historical orders)
MERGE INTO COCO_DB.SOURCE_ERP.ORDER_ITEMS AS tgt
USING (
  WITH seq AS (
    SELECT
      ROW_NUMBER() OVER (ORDER BY SEQ4()) AS n
    FROM TABLE(GENERATOR(ROWCOUNT => 46))
  ),
  lines AS (
    SELECT
      6000 + (2 * n) - 1 AS order_item_id,
      5000 + n AS order_id,
      1001 + MOD(n - 1, 8) AS product_id,
      CASE
        WHEN n IN (15, 38) THEN 18
        ELSE 2 + MOD(n, 4)
      END AS quantity
    FROM seq
    UNION ALL
    SELECT
      6000 + (2 * n) AS order_item_id,
      5000 + n AS order_id,
      1001 + MOD(n + 2, 8) AS product_id,
      1 + MOD(n, 3) AS quantity
    FROM seq
  )
  SELECT
    l.order_item_id,
    l.order_id,
    l.product_id,
    l.quantity,
    ROUND(l.quantity * p.unit_price, 2)::NUMBER(14, 2) AS line_total
  FROM lines AS l
  INNER JOIN COCO_DB.SOURCE_ERP.PRODUCTS AS p
    ON l.product_id = p.product_id
) AS src
  ON tgt.order_item_id = src.order_item_id
WHEN NOT MATCHED THEN
  INSERT (order_item_id, order_id, product_id, quantity, line_total)
  VALUES (src.order_item_id, src.order_id, src.product_id, src.quantity, src.line_total);

-- 10. Shipments (46 shipments matching the 46 orders, including delayed shipments for ML/AI)
MERGE INTO COCO_DB.SOURCE_ERP.SHIPMENTS AS tgt
USING (
  WITH seq AS (
    SELECT
      ROW_NUMBER() OVER (ORDER BY SEQ4()) AS n
    FROM TABLE(GENERATOR(ROWCOUNT => 46))
  )
  SELECT
    7000 + s.n AS shipment_id,
    o.order_id,
    301 + MOD(s.n - 1, 4) AS warehouse_id,
    CASE
      WHEN MOD(s.n, 7) = 0 THEN DATEADD('day', 6, o.order_date)
      WHEN s.n IN (19, 33) THEN DATEADD('day', 8, o.order_date)
      ELSE DATEADD('day', 1 + MOD(s.n, 2), o.order_date)
    END AS shipped_date,
    CASE MOD(s.n, 4)
      WHEN 0 THEN 'Purolator'
      WHEN 1 THEN 'DHL Express'
      WHEN 2 THEN 'FedEx Freight'
      ELSE 'UPS Supply Chain'
    END AS carrier,
    CASE
      WHEN MOD(s.n, 7) = 0 OR s.n IN (19, 33) THEN 'DELAYED'
      WHEN s.n >= 42 THEN 'IN_TRANSIT'
      ELSE 'DELIVERED'
    END AS shipment_status
  FROM seq AS s
  INNER JOIN COCO_DB.SOURCE_ERP.ORDERS AS o
    ON o.order_id = 5000 + s.n
) AS src
  ON tgt.shipment_id = src.shipment_id
WHEN NOT MATCHED THEN
  INSERT (shipment_id, order_id, warehouse_id, shipped_date, carrier, shipment_status)
  VALUES (src.shipment_id, src.order_id, src.warehouse_id, src.shipped_date, src.carrier, src.shipment_status);
