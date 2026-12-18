"""COCO Data & AI Platform (V2) — Live Python ERP CDC Simulator.

Streams realistic, referentially intact INSERT, UPDATE, and DELETE events into
all 10 tables in COCO_DB.SOURCE_ERP so Snowflake Streams, Dynamic Tables,
SCD Type 2 merges, Schema Drift sync, Cortex AI, ML anomaly detection, and
Data Quality observability can be exercised end-to-end.

Authentication (environment variables, never hardcoded):
  SNOWFLAKE_ACCOUNT           (required)
  SNOWFLAKE_USER              (required)
  SNOWFLAKE_PRIVATE_KEY_RAW   (preferred — Key-Pair JWT)
  SNOWFLAKE_PASSWORD          (fallback — V1 password auth)
  SNOWFLAKE_ROLE              (default: ACCOUNTADMIN)
  SNOWFLAKE_WAREHOUSE         (default: COCO_ETL_WH)
  SNOWFLAKE_DATABASE          (default: COCO_DB)

Examples:
  # Dry-run locally without connecting to Snowflake
  python simulator/erp_cdc_simulator.py --cycles 2 --dry-run

  # Stream 5 live CDC cycles (10s apart) into Snowflake
  python simulator/erp_cdc_simulator.py --cycles 5 --interval 10

  # Continuous real-time stream with revenue anomaly injection
  python simulator/erp_cdc_simulator.py --continuous --interval 15 --inject-anomaly
"""

from __future__ import annotations

import argparse
import datetime as dt
import logging
import os
import random
import sys
import time
from dataclasses import dataclass
from typing import Any

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s | %(levelname)-7s | %(message)s",
    datefmt="%Y-%m-%d %H:%M:%S",
)
logger = logging.getLogger("coco-erp-simulator")

CARRIERS = ["UPS", "FedEx", "DHL", "Purolator", "Canada Post"]
TIERS = ["SMB", "Mid-Market", "Enterprise"]
ORDER_STATUSES = ["CONFIRMED", "IN_TRANSIT", "DELIVERED", "DELAYED"]

EXPANSION_REGIONS = [
    (5, "Latin America", "BR"),
    (6, "Middle East", "AE"),
    (7, "Oceania", "AU"),
]

EXPANSION_CATEGORIES = [
    (50, "IoT Telemetry"),
    (60, "Cold Chain Sensors"),
    (70, "Robotics Parts"),
]

EXPANSION_SUPPLIERS = [
    (205, "Andes Logistics Hardware", "sales@andes-hw.example.com", 5),
    (206, "Gulf Automation Corp", "orders@gulf-auto.example.com", 6),
    (207, "Southern Cross Components", "supply@southerncross.example.com", 7),
]

EXPANSION_WAREHOUSES = [
    (305, "Sao Paulo Fulfillment Hub", 5),
    (306, "Dubai Logistics Center", 6),
    (307, "Sydney Distribution Hub", 7),
]

EXPANSION_PRODUCTS = [
    (1009, "Smart Pallet Tracker V2", 50, 205, 189.00),
    (1010, "Cold-Chain Temp Logger", 60, 206, 129.50),
    (1011, "LiDAR AGV Sensor Module", 70, 207, 1490.00),
]

COMPANY_PREFIXES = [
    "Apex", "Beacon", "Crestline", "Delta", "Evergreen",
    "Frontier", "Horizon", "Keystone", "Meridian", "Summit",
]
COMPANY_SUFFIXES = [
    "Logistics", "Distribution", "Freight", "Retail", "Supply Co", "Commerce",
]


@dataclass
class CycleSummary:
    cycle: int
    regions_upserted: int = 0
    categories_upserted: int = 0
    suppliers_upserted: int = 0
    warehouses_upserted: int = 0
    products_upserted: int = 0
    customers_inserted: int = 0
    customers_updated: int = 0
    customers_deleted: int = 0
    inventory_updated: int = 0
    orders_inserted: int = 0
    order_items_inserted: int = 0
    shipments_inserted: int = 0
    anomaly_injected: bool = False
    drift_injected: bool = False


def connect_snowflake() -> Any:
    """Create a Snowflake connection using Key-Pair JWT (preferred) or password fallback."""
    import snowflake.connector

    account = os.environ.get("SNOWFLAKE_ACCOUNT", "").strip()
    user = os.environ.get("SNOWFLAKE_USER", "").strip()
    private_key_raw = os.environ.get("SNOWFLAKE_PRIVATE_KEY_RAW", "").strip()
    password = os.environ.get("SNOWFLAKE_PASSWORD", "").strip()
    role = os.environ.get("SNOWFLAKE_ROLE", "ACCOUNTADMIN").strip() or "ACCOUNTADMIN"
    warehouse = os.environ.get("SNOWFLAKE_WAREHOUSE", "COCO_ETL_WH").strip() or "COCO_ETL_WH"
    database = os.environ.get("SNOWFLAKE_DATABASE", "COCO_DB").strip() or "COCO_DB"

    if not account or not user:
        raise ValueError("SNOWFLAKE_ACCOUNT and SNOWFLAKE_USER environment variables are required.")

    conn_kwargs: dict[str, Any] = {
        "account": account,
        "user": user,
        "role": role,
        "warehouse": warehouse,
        "database": database,
        "schema": "SOURCE_ERP",
    }

    if private_key_raw:
        from cryptography.hazmat.backends import default_backend
        from cryptography.hazmat.primitives import serialization

        p_key = serialization.load_pem_private_key(
            private_key_raw.encode("utf-8"),
            password=None,
            backend=default_backend(),
        )
        conn_kwargs["private_key"] = p_key.private_bytes(
            encoding=serialization.Encoding.DER,
            format=serialization.PrivateFormat.PKCS8,
            encryption_algorithm=serialization.NoEncryption(),
        )
        logger.info("Connecting to Snowflake as %s (role=%s) via Key-Pair JWT.", user, role)
    elif password:
        conn_kwargs["password"] = password
        logger.warning("Connecting to Snowflake as %s (role=%s) via V1 password fallback.", user, role)
    else:
        raise ValueError("Set SNOWFLAKE_PRIVATE_KEY_RAW (preferred) or SNOWFLAKE_PASSWORD.")

    return snowflake.connector.connect(**conn_kwargs)


def _fetch_scalar(cur: Any, sql: str, default: int = 0) -> int:
    cur.execute(sql)
    row = cur.fetchone()
    return int(row[0]) if row and row[0] is not None else default


def _fetch_list(cur: Any, sql: str) -> list[tuple[Any, ...]]:
    cur.execute(sql)
    return list(cur.fetchall())


def run_cdc_cycle(
    cur: Any | None,
    cycle_num: int,
    inject_anomaly: bool = False,
    inject_drift: bool = False,
    dry_run: bool = False,
) -> CycleSummary:
    """Execute one referentially intact CDC cycle across all 10 SOURCE_ERP tables."""
    summary = CycleSummary(cycle=cycle_num)
    rng = random.Random()

    # -------------------------------------------------------------------------
    # 1-5. Reference & Catalog Tables (REGIONS, PRODUCT_CATEGORIES, SUPPLIERS,
    #      WAREHOUSES, PRODUCTS) — idempotent MERGE upserts + live price ticks
    # -------------------------------------------------------------------------
    idx = (cycle_num - 1) % len(EXPANSION_REGIONS)
    reg_id, reg_name, reg_cc = EXPANSION_REGIONS[idx]
    cat_id, cat_name = EXPANSION_CATEGORIES[idx]
    sup_id, sup_name, sup_email, sup_reg = EXPANSION_SUPPLIERS[idx]
    wh_id, wh_name, wh_reg = EXPANSION_WAREHOUSES[idx]
    prod_id, prod_name, prod_cat, prod_sup, base_price = EXPANSION_PRODUCTS[idx]
    live_price = round(base_price * rng.uniform(0.96, 1.06), 2)

    if not dry_run and cur is not None:
        cur.execute(
            """
            MERGE INTO COCO_DB.SOURCE_ERP.REGIONS AS t
            USING (SELECT %s AS region_id, %s AS region_name, %s AS country_code) AS s
              ON t.region_id = s.region_id
            WHEN MATCHED THEN UPDATE SET t.region_name = s.region_name, t.updated_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT (region_id, region_name, country_code) VALUES (s.region_id, s.region_name, s.country_code)
            """,
            (reg_id, reg_name, reg_cc),
        )
        cur.execute(
            """
            MERGE INTO COCO_DB.SOURCE_ERP.PRODUCT_CATEGORIES AS t
            USING (SELECT %s AS category_id, %s AS category_name) AS s
              ON t.category_id = s.category_id
            WHEN MATCHED THEN UPDATE SET t.category_name = s.category_name, t.updated_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT (category_id, category_name) VALUES (s.category_id, s.category_name)
            """,
            (cat_id, cat_name),
        )
        cur.execute(
            """
            MERGE INTO COCO_DB.SOURCE_ERP.SUPPLIERS AS t
            USING (SELECT %s AS supplier_id, %s AS supplier_name, %s AS contact_email, %s AS region_id) AS s
              ON t.supplier_id = s.supplier_id
            WHEN MATCHED THEN UPDATE SET t.contact_email = s.contact_email, t.updated_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT (supplier_id, supplier_name, contact_email, region_id)
              VALUES (s.supplier_id, s.supplier_name, s.contact_email, s.region_id)
            """,
            (sup_id, sup_name, sup_email, sup_reg),
        )
        cur.execute(
            """
            MERGE INTO COCO_DB.SOURCE_ERP.WAREHOUSES AS t
            USING (SELECT %s AS warehouse_id, %s AS warehouse_name, %s AS region_id) AS s
              ON t.warehouse_id = s.warehouse_id
            WHEN MATCHED THEN UPDATE SET t.warehouse_name = s.warehouse_name, t.updated_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT (warehouse_id, warehouse_name, region_id)
              VALUES (s.warehouse_id, s.warehouse_name, s.region_id)
            """,
            (wh_id, wh_name, wh_reg),
        )
        cur.execute(
            """
            MERGE INTO COCO_DB.SOURCE_ERP.PRODUCTS AS t
            USING (SELECT %s AS product_id, %s AS product_name, %s AS category_id, %s AS supplier_id, %s AS unit_price) AS s
              ON t.product_id = s.product_id
            WHEN MATCHED THEN UPDATE SET t.unit_price = s.unit_price, t.updated_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT (product_id, product_name, category_id, supplier_id, unit_price)
              VALUES (s.product_id, s.product_name, s.category_id, s.supplier_id, s.unit_price)
            """,
            (prod_id, prod_name, prod_cat, prod_sup, live_price),
        )

    summary.regions_upserted = 1
    summary.categories_upserted = 1
    summary.suppliers_upserted = 1
    summary.warehouses_upserted = 1
    summary.products_upserted = 1

    # -------------------------------------------------------------------------
    # 6. CUSTOMERS — INSERT new customer + UPDATE existing tier (SCD2 test)
    #    + periodic DELETE of synthetic customer >= 8000 (SCD2 soft-delete test)
    # -------------------------------------------------------------------------
    if not dry_run and cur is not None:
        next_cust_id = max(8000, _fetch_scalar(cur, "SELECT COALESCE(MAX(customer_id), 8000) FROM COCO_DB.SOURCE_ERP.CUSTOMERS") + 1)
        region_ids = [r[0] for r in _fetch_list(cur, "SELECT region_id FROM COCO_DB.SOURCE_ERP.REGIONS")] or [1]
        existing_customers = _fetch_list(cur, "SELECT customer_id, tier FROM COCO_DB.SOURCE_ERP.CUSTOMERS ORDER BY customer_id")
    else:
        next_cust_id = 8000 + cycle_num
        region_ids = [1, 2, 3, 4, reg_id]
        existing_customers = [(101, "Enterprise"), (102, "Mid-Market")]

    new_cust_name = f"{rng.choice(COMPANY_PREFIXES)} {rng.choice(COMPANY_SUFFIXES)} #{next_cust_id}"
    slug = new_cust_name.lower().replace(" ", "").replace("#", "")
    new_cust_email = f"ops@{slug}.example.com"
    new_cust_region = rng.choice(region_ids)
    new_cust_tier = rng.choice(TIERS)

    if not dry_run and cur is not None:
        cur.execute(
            """
            INSERT INTO COCO_DB.SOURCE_ERP.CUSTOMERS (customer_id, customer_name, email, region_id, tier)
            VALUES (%s, %s, %s, %s, %s)
            """,
            (next_cust_id, new_cust_name, new_cust_email, new_cust_region, new_cust_tier),
        )
    summary.customers_inserted = 1

    if existing_customers:
        upd_cid, old_tier = rng.choice(existing_customers)
        new_tier = rng.choice([t for t in TIERS if t != old_tier] or TIERS)
        if not dry_run and cur is not None:
            cur.execute(
                """
                UPDATE COCO_DB.SOURCE_ERP.CUSTOMERS
                SET tier = %s, updated_at = CURRENT_TIMESTAMP()
                WHERE customer_id = %s
                """,
                (new_tier, upd_cid),
            )
        summary.customers_updated = 1

    # Every 3rd cycle, delete one older synthetic customer (>= 8000) to exercise SCD2 DELETE propagation
    if cycle_num % 3 == 0:
        if not dry_run and cur is not None:
            cur.execute(
                """
                SELECT customer_id FROM COCO_DB.SOURCE_ERP.CUSTOMERS
                WHERE customer_id >= 8000 AND customer_id <> %s
                ORDER BY customer_id ASC LIMIT 1
                """,
                (next_cust_id,),
            )
            del_row = cur.fetchone()
            if del_row:
                cur.execute("DELETE FROM COCO_DB.SOURCE_ERP.CUSTOMERS WHERE customer_id = %s", (del_row[0],))
                summary.customers_deleted = 1
        else:
            summary.customers_deleted = 1

    # -------------------------------------------------------------------------
    # 7. INVENTORY — upsert new warehouse/product stock + fluctuate existing qty
    # -------------------------------------------------------------------------
    if not dry_run and cur is not None:
        next_inv_id = max(900, _fetch_scalar(cur, "SELECT COALESCE(MAX(inventory_id), 900) FROM COCO_DB.SOURCE_ERP.INVENTORY") + 1)
        inv_qty = rng.choice([14, 55, 240, 1180])
        cur.execute(
            """
            MERGE INTO COCO_DB.SOURCE_ERP.INVENTORY AS t
            USING (SELECT %s AS warehouse_id, %s AS product_id, %s AS qty_on_hand) AS s
              ON t.warehouse_id = s.warehouse_id AND t.product_id = s.product_id
            WHEN MATCHED THEN UPDATE SET t.qty_on_hand = s.qty_on_hand, t.updated_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT (inventory_id, warehouse_id, product_id, qty_on_hand)
              VALUES (%s, s.warehouse_id, s.product_id, s.qty_on_hand)
            """,
            (wh_id, prod_id, inv_qty, next_inv_id),
        )
    summary.inventory_updated = 1

    # -------------------------------------------------------------------------
    # 8-10. ORDERS, ORDER_ITEMS, SHIPMENTS — 2 realistic multi-line orders/cycle
    # -------------------------------------------------------------------------
    if not dry_run and cur is not None:
        next_order_id = max(10000, _fetch_scalar(cur, "SELECT COALESCE(MAX(order_id), 10000) FROM COCO_DB.SOURCE_ERP.ORDERS") + 1)
        next_item_id = max(20000, _fetch_scalar(cur, "SELECT COALESCE(MAX(order_item_id), 20000) FROM COCO_DB.SOURCE_ERP.ORDER_ITEMS") + 1)
        next_ship_id = max(30000, _fetch_scalar(cur, "SELECT COALESCE(MAX(shipment_id), 30000) FROM COCO_DB.SOURCE_ERP.SHIPMENTS") + 1)
        cust_ids = [r[0] for r in _fetch_list(cur, "SELECT customer_id FROM COCO_DB.SOURCE_ERP.CUSTOMERS")] or [next_cust_id]
        products = _fetch_list(cur, "SELECT product_id, unit_price FROM COCO_DB.SOURCE_ERP.PRODUCTS") or [(prod_id, live_price)]
        wh_ids = [r[0] for r in _fetch_list(cur, "SELECT warehouse_id FROM COCO_DB.SOURCE_ERP.WAREHOUSES")] or [wh_id]
    else:
        next_order_id = 10000 + cycle_num * 10
        next_item_id = 20000 + cycle_num * 20
        next_ship_id = 30000 + cycle_num * 10
        cust_ids = [101, 102, next_cust_id]
        products = [(1001, 249.99), (1004, 899.00), (prod_id, live_price)]
        wh_ids = [301, 302, wh_id]

    today = dt.date.today()
    for order_offset in range(2):
        oid = next_order_id + order_offset
        cid = rng.choice(cust_ids)
        is_spike = inject_anomaly and (order_offset == 0)
        line_count = rng.randint(1, 3)
        chosen_products = rng.sample(products, k=min(line_count, len(products)))

        order_total = 0.0
        item_rows: list[tuple[int, int, int, int, float]] = []
        for p_id, u_price in chosen_products:
            qty = rng.randint(40, 75) if is_spike else rng.randint(1, 6)
            line_tot = round(float(u_price) * qty, 2)
            order_total = round(order_total + line_tot, 2)
            item_rows.append((next_item_id, oid, int(p_id), qty, line_tot))
            next_item_id += 1

        is_delayed = rng.random() < 0.25
        order_status = "DELAYED" if is_delayed else rng.choice(["CONFIRMED", "IN_TRANSIT", "DELIVERED"])
        ship_lag = rng.randint(5, 8) if is_delayed else rng.randint(1, 3)
        ship_date = today + dt.timedelta(days=ship_lag)
        ship_status = "DELAYED" if is_delayed else ("DELIVERED" if order_status == "DELIVERED" else "IN_TRANSIT")
        carrier = rng.choice(CARRIERS)
        ship_wh = rng.choice(wh_ids)

        if not dry_run and cur is not None:
            cur.execute(
                """
                INSERT INTO COCO_DB.SOURCE_ERP.ORDERS (order_id, customer_id, order_date, order_status, total_amount)
                VALUES (%s, %s, %s, %s, %s)
                """,
                (oid, cid, today, order_status, order_total),
            )
            cur.executemany(
                """
                INSERT INTO COCO_DB.SOURCE_ERP.ORDER_ITEMS (order_item_id, order_id, product_id, quantity, line_total)
                VALUES (%s, %s, %s, %s, %s)
                """,
                item_rows,
            )
            cur.execute(
                """
                INSERT INTO COCO_DB.SOURCE_ERP.SHIPMENTS (shipment_id, order_id, warehouse_id, shipped_date, carrier, shipment_status)
                VALUES (%s, %s, %s, %s, %s, %s)
                """,
                (next_ship_id, oid, ship_wh, ship_date, carrier, ship_status),
            )

        next_ship_id += 1
        summary.orders_inserted += 1
        summary.order_items_inserted += len(item_rows)
        summary.shipments_inserted += 1
        if is_spike:
            summary.anomaly_injected = True

    # -------------------------------------------------------------------------
    # Optional Schema Drift Test (adds next missing realistic non-breaking column)
    # -------------------------------------------------------------------------
    if inject_drift and cycle_num == 1:
        drift_candidates = [
            ("LOYALTY_TIER_SCORE", "NUMBER(10, 2)"),
            ("CREDIT_LIMIT_USD", "NUMBER(12, 2)"),
            ("PREFERRED_CHANNEL", "VARCHAR(50)"),
            ("ACCOUNT_MANAGER_CODE", "VARCHAR(32)"),
        ]
        if not dry_run and cur is not None:
            existing_cols = {
                str(r[0]).upper()
                for r in _fetch_list(
                    cur,
                    """
                    SELECT COLUMN_NAME
                    FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS
                    WHERE TABLE_SCHEMA = 'SOURCE_ERP' AND TABLE_NAME = 'CUSTOMERS'
                    """,
                )
            }
            for col_name, col_type in drift_candidates:
                if col_name not in existing_cols:
                    cur.execute(
                        f"ALTER TABLE COCO_DB.SOURCE_ERP.CUSTOMERS ADD COLUMN IF NOT EXISTS {col_name} {col_type}"
                    )
                    logger.info("Injected non-breaking schema drift column: SOURCE_ERP.CUSTOMERS.%s %s", col_name, col_type)
                    summary.drift_injected = True
                    break
            else:
                logger.info("All %d curated drift columns already exist on SOURCE_ERP.CUSTOMERS.", len(drift_candidates))
        else:
            summary.drift_injected = True

    return summary


def main() -> int:
    parser = argparse.ArgumentParser(description="COCO V2 Live ERP CDC Simulator (All 10 SOURCE_ERP tables)")
    parser.add_argument("--cycles", type=int, default=3, help="Number of CDC cycles to stream (ignored if --continuous)")
    parser.add_argument("--interval", type=float, default=5.0, help="Seconds to sleep between cycles")
    parser.add_argument("--continuous", action="store_true", help="Stream continuously until interrupted (Ctrl+C)")
    parser.add_argument("--inject-anomaly", action="store_true", help="Inject a high-revenue anomaly order each cycle")
    parser.add_argument("--inject-drift", action="store_true", help="Add non-breaking column loyalty_tier_score on cycle 1")
    parser.add_argument("--dry-run", action="store_true", help="Simulate locally without connecting to Snowflake")
    args = parser.parse_args()

    conn = None
    cur = None
    try:
        if not args.dry_run:
            conn = connect_snowflake()
            cur = conn.cursor()
        else:
            logger.info("DRY-RUN mode enabled: no Snowflake connection will be opened.")

        cycle = 0
        while args.continuous or cycle < args.cycles:
            cycle += 1
            res = run_cdc_cycle(
                cur=cur,
                cycle_num=cycle,
                inject_anomaly=args.inject_anomaly,
                inject_drift=args.inject_drift,
                dry_run=args.dry_run,
            )
            if conn is not None:
                conn.commit()
            logger.info(
                "Cycle %d complete | ref_upserts=5 cust(+%d/~%d/-%d) inv(~%d) orders(+%d) items(+%d) ships(+%d) anomaly=%s drift=%s",
                res.cycle,
                res.customers_inserted,
                res.customers_updated,
                res.customers_deleted,
                res.inventory_updated,
                res.orders_inserted,
                res.order_items_inserted,
                res.shipments_inserted,
                res.anomaly_injected,
                res.drift_injected,
            )
            if args.continuous or cycle < args.cycles:
                time.sleep(max(0.0, args.interval))
        return 0
    except KeyboardInterrupt:
        logger.info("Simulator stopped by user.")
        return 0
    finally:
        if cur is not None:
            cur.close()
        if conn is not None:
            conn.close()


if __name__ == "__main__":
    sys.exit(main())
