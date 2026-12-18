# 01. System Architecture — COCO Data & AI Platform (V2)

**Platform**: Snowflake Data & AI Automation Platform (`COCO_DB`)
**Branch**: `feat/v2-data-ai-platform`
**Date**: 2026-12-17
**Owner**: Principal Data & AI Architect (Stage 1 Handoff)

---

## 1. Executive Overview & V1 → V2 Transformation

V2 upgrades the V1 `COCO_DB` prototype into an enterprise-grade, non-destructive, metadata-driven **Snowflake Data & AI Automation Platform**. It eliminates all **16 V1 QA bugs** and **13 V1 security vulnerabilities** while expanding coverage from 2 ERP tables to all **10 ERP tables** using Snowflake Dynamic Tables, Serverless Task Graphs, Cortex AI/ML, Data Metric Functions (DMFs), Object Tagging & Dynamic Data Masking, and a Streamlit in Snowflake AI Control Tower.

### V1 Remediation Matrix (Summary)

| Category | V1 Defect | V2 Architectural Fix |
|---|---|---|
| **Data Safety** | 18 destructive `CREATE OR REPLACE` statements on tables, streams, integrations, and tasks | Strictly non-destructive `CREATE ... IF NOT EXISTS` and `CREATE OR ALTER` across all stateful objects; stray `sql/01_phase2_control_plane.sql` deleted |
| **Idempotency** | `step_05` seed inserts & `step_07` registry inserts duplicate/fail on re-run | `MERGE`-based idempotent seeding; `step_05` and `step_11` excluded from production `deploy.yml` |
| **Schema Drift** | Precision/scale/length dropped; only `ADD_COLUMN`; no `EXCEPTION` handler; dead registry | Precision-preserving `SP_SYNC_SCHEMA_DRIFT` (`EXECUTE AS CALLER`, strict regex + registry allowlist, double-quoted identifiers, `ADD_COLUMN` + `DROP_COLUMN_ALERT` + `TYPE_CHANGE_ALERT`, updates `PIPELINE_TABLE_REGISTRY`) |
| **SCD Type 2** | Ignores hard `DELETE`s; timestamp skew; no `IS DISTINCT FROM`; ignores drifted columns | Single `v_now := CURRENT_TIMESTAMP()`, `IS DISTINCT FROM` change detection, hard `DELETE` expiration, dynamic SQL propagation for drifted columns |
| **ERP Coverage** | 8 of 10 ERP tables orphaned; `STR_PRODUCTS`/`STR_ORDERS` unconsumed & going stale | `CHANGE_TRACKING = TRUE` on all 10 ERP tables + 5 Snowflake Dynamic Tables covering all 10 ERP tables; only `STR_CUSTOMERS` retained (actively consumed by SCD2) |
| **Orchestration** | Single hardcoded `COMPUTE_WH` task; no retries, no error integration, no DAG | Serverless Task Graph (`USER_TASK_MANAGED_INITIAL_WAREHOUSE_SIZE = 'XSMALL'`, `TASK_AUTO_RETRY_ATTEMPTS = 2`, `ERROR_INTEGRATION = COCO_WEBHOOK_INT`) |
| **Security & PII** | SQLi in `SP_SYNC_SCHEMA_DRIFT`; `EXECUTE AS OWNER`; `USE ROLE ACCOUNTADMIN` in CI; password auth; hardcoded personal email; unmasked PII | `step_00_admin_bootstrap.sql` (one-time); 5 least-privilege roles; externalized `OPENFLOW_CTL.ALERT_CONFIG`; `GOVERNANCE.PII_CLASSIFICATION` tag + `MASK_PII_EMAIL`; Key-Pair JWT / OIDC CI/CD with 40-char SHA-pinned actions |

---

## 2. End-to-End Architecture & Dataflow

```
+---------------------------------------------------------------------------------------------------+
|                                   SNOWFLAKE DATABASE: COCO_DB                                     |
+---------------------------------------------------------------------------------------------------+
|                                                                                                   |
|  [BRONZE: SOURCE_ERP]                     [GOLD: TARGET_MART]                                     |
|  10 Normalized ERP Tables                 5 Dynamic Tables + Curated SCD2/Fact                    |
|  (CHANGE_TRACKING = TRUE)                 +---------------------------------------------------+   |
|  - REGIONS                                | - DIM_CUSTOMERS_SCD2 (Physical SCD2 via Stream)   |   |
|  - CUSTOMERS ----(STR_CUSTOMERS)--------->| - DT_DIM_CUSTOMERS_SCD2 (DT: SCD2 + REGIONS)      |   |
|  - SUPPLIERS                              | - FACT_ORDERS (Physical/Compatible Fact)          |   |
|  - PRODUCT_CATEGORIES ------------------->| - DT_FACT_ORDERS (DT: ORDERS+ITEMS+CUST+REGIONS)  |   |
|  - PRODUCTS ----------------------------->| - DT_DIM_PRODUCTS (DT: PROD+CAT+SUPP+REGIONS)     |   |
|  - WAREHOUSES                            | - DT_FACT_SHIPMENTS (DT: SHIP+ORD+WH+REGIONS)     |   |
|  - INVENTORY ---------------------------->| - DT_INVENTORY_HEALTH (DT: INV+PROD+WH+REGIONS)   |   |
|  - ORDERS                                 | - COCO_CATALOG_SEARCH_SVC (Cortex Search Service) |   |
|  - ORDER_ITEMS                            +---------------------------------------------------+   |
|  - SHIPMENTS                                        |                      |                      |
|         |                                           v                      v                      |
|         |                             [AI & OBSERVABILITY: AI_OPS]  [SEMANTIC & UX LAYER]         |
|         v                             - AI_CUSTOMER_INTELLIGENCE    - semantic_models/            |
|  [CONTROL PLANE: OPENFLOW_CTL]        - AI_ORDER_RISK_CLASSIFICATION  coco_erp_semantic_model.yaml|
|  - ALERT_CONFIG                       - AI_CATALOG_EMBEDDINGS       - app/                        |
|  - PIPELINE_TABLE_REGISTRY            - ML_REVENUE_ANOMALY_MODEL      streamlit_control_tower.py  |
|  - SCHEMA_DRIFT_AUDIT_LOG (Append)    - ML_SHIPMENT_DELAY_ANOMALY_MODEL                           |
|  - PIPELINE_RUN_AUDIT (Append)        - ML_REVENUE_FORECAST_MODEL (30d)                           |
|  - SP_SYNC_SCHEMA_DRIFT               - ML_DEMAND_FORECAST_MODEL (30d)                            |
|  - SP_SYNC_ALL_REGISTERED_DRIFT       - COCO_EVENT_TABLE + DMFs + Snowflake Alerts                |
|  - SP_MERGE_DIM_CUSTOMERS                                                                         |
|  - Serverless Task Graph (5 Tasks)    [GOVERNANCE: GOVERNANCE]                                    |
|                                       - Tag: PII_CLASSIFICATION                                   |
|                                       - Policy: MASK_PII_EMAIL                                    |
+---------------------------------------------------------------------------------------------------+
```

---

## 3. Schema Architecture

| Schema | Layer | Purpose | Primary Owner Role |
|---|---|---|---|
| `SOURCE_ERP` | Bronze / Raw | 10 normalized ERP source tables with `CHANGE_TRACKING = TRUE` and `STR_CUSTOMERS` stream | `COCO_DEPLOY_ROLE` |
| `TARGET_MART` | Gold / Analytics | Curated SCD2 (`DIM_CUSTOMERS_SCD2`), `FACT_ORDERS`, 5 Dynamic Tables covering all 10 ERP tables, and `COCO_CATALOG_SEARCH_SVC` | `COCO_DEPLOY_ROLE` |
| `OPENFLOW_CTL` | Control Plane | Alert config, metadata registry, append-only audit tables, drift/SCD2 procedures, and Serverless Task Graph | `COCO_DEPLOY_ROLE` (executed by `COCO_TASK_ROLE`) |
| `AI_OPS` | AI, ML & Observability | Cortex AI enriched tables, embeddings, Cortex ML Anomaly & Forecast models/outputs, Event Table, custom DMFs, and Alerts | `COCO_DEPLOY_ROLE` (executed by `COCO_AI_ROLE` / `COCO_TASK_ROLE`) |
| `GOVERNANCE` | Security & Compliance | Object tags (`PII_CLASSIFICATION`) and Dynamic Data Masking policies (`MASK_PII_EMAIL`) | `COCO_DEPLOY_ROLE` (policy admin grant from `step_00`) |

---

## 4. Serverless Task Graph (DAG) Execution Flow

All 5 tasks live in `COCO_DB.OPENFLOW_CTL` and execute under `COCO_TASK_ROLE` using Snowflake Serverless Compute (`USER_TASK_MANAGED_INITIAL_WAREHOUSE_SIZE = 'XSMALL'`, `TASK_AUTO_RETRY_ATTEMPTS = 2`, `ERROR_INTEGRATION = COCO_WEBHOOK_INT`):

```
[1] TSK_ROOT_DRIFT_CHECK  (SCHEDULE = '5 MINUTE')
      Calls: OPENFLOW_CTL.SP_SYNC_ALL_REGISTERED_DRIFT()
      │
      ▼
[2] TSK_MERGE_DIM_CUSTOMERS  (AFTER TSK_ROOT_DRIFT_CHECK)
      Condition: WHEN SYSTEM$STREAM_HAS_DATA('COCO_DB.SOURCE_ERP.STR_CUSTOMERS')
      Calls: OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS()
      │
      ▼
[3] TSK_CORTEX_AI_ENRICHMENT  (AFTER TSK_MERGE_DIM_CUSTOMERS)
      Calls: AI_OPS.SP_RUN_CORTEX_ENRICHMENT()
      │
      ▼
[4] TSK_ML_ANOMALY_AND_FORECAST  (AFTER TSK_CORTEX_AI_ENRICHMENT)
      Calls: AI_OPS.SP_RUN_ML_ANOMALY_AND_FORECAST()
      │
      ▼
[5] TSK_DQ_OBSERVABILITY_CHECK  (AFTER TSK_ML_ANOMALY_AND_FORECAST)
      Calls: AI_OPS.SP_RUN_DQ_OBSERVABILITY_SUMMARY()
```

> **Note on DAG Progression**: Because `TSK_MERGE_DIM_CUSTOMERS` has a `WHEN SYSTEM$STREAM_HAS_DATA(...)` condition, child tasks `TSK_CORTEX_AI_ENRICHMENT`, `TSK_ML_ANOMALY_AND_FORECAST`, and `TSK_DQ_OBSERVABILITY_CHECK` only execute when new customer CDC changes arrive—minimizing Cortex AI/ML credit consumption. In addition, an independent scheduled task `TSK_DAILY_ML_FORECAST_REFRESH` (`SCHEDULE = 'USING CRON 0 6 * * * UTC'`) ensures daily ML retraining/forecasting runs even on days without customer master changes.

---

## 5. Complete Object Inventory

| Schema | Object Type | Object Name | Defined In |
|---|---|---|---|
| Account | Roles (5) | `COCO_DEPLOY_ROLE`, `COCO_TASK_ROLE`, `COCO_AI_ROLE`, `COCO_ANALYST_ROLE`, `COCO_PII_READER` | `step_00` |
| Account | Integrations (2) | `COCO_EMAIL_INT` (EMAIL), `COCO_WEBHOOK_INT` (WEBHOOK) | `step_00` |
| Account | Database | `COCO_DB` | `step_01` |
| `OPENFLOW_CTL` | Table | `ALERT_CONFIG` | `step_02` |
| `OPENFLOW_CTL` | Tables (3) | `PIPELINE_TABLE_REGISTRY`, `SCHEMA_DRIFT_AUDIT_LOG`, `PIPELINE_RUN_AUDIT` | `step_03` |
| `SOURCE_ERP` | Tables (10) | `REGIONS`, `CUSTOMERS`, `SUPPLIERS`, `PRODUCT_CATEGORIES`, `PRODUCTS`, `WAREHOUSES`, `INVENTORY`, `ORDERS`, `ORDER_ITEMS`, `SHIPMENTS` | `step_04` |
| `SOURCE_ERP` | Stream (1) | `STR_CUSTOMERS` (plus `CHANGE_TRACKING = TRUE` on all 10 tables) | `step_06` |
| `TARGET_MART` | Tables (2) | `DIM_CUSTOMERS_SCD2`, `FACT_ORDERS` | `step_07` |
| `TARGET_MART` | Dynamic Tables (5) | `DT_DIM_CUSTOMERS_SCD2`, `DT_FACT_ORDERS`, `DT_DIM_PRODUCTS`, `DT_FACT_SHIPMENTS`, `DT_INVENTORY_HEALTH` | `step_07` |
| `OPENFLOW_CTL` | Procedures (3) | `SP_SYNC_SCHEMA_DRIFT`, `SP_SYNC_ALL_REGISTERED_DRIFT`, `SP_MERGE_DIM_CUSTOMERS` | `step_08`, `step_09` |
| `OPENFLOW_CTL` | Tasks (6) | `TSK_ROOT_DRIFT_CHECK`, `TSK_MERGE_DIM_CUSTOMERS`, `TSK_CORTEX_AI_ENRICHMENT`, `TSK_ML_ANOMALY_AND_FORECAST`, `TSK_DQ_OBSERVABILITY_CHECK`, `TSK_DAILY_ML_FORECAST_REFRESH` | `step_10` |
| `AI_OPS` | Tables (3) | `AI_CUSTOMER_INTELLIGENCE`, `AI_ORDER_RISK_CLASSIFICATION`, `AI_CATALOG_EMBEDDINGS` | `step_12` |
| `TARGET_MART` | Cortex Search | `COCO_CATALOG_SEARCH_SVC` | `step_12` |
| `AI_OPS` | Procedure | `SP_RUN_CORTEX_ENRICHMENT` | `step_12` |
| `AI_OPS` | Views (2) | `VW_ML_DAILY_REVENUE`, `VW_ML_DAILY_SHIPMENT_DELAYS` | `step_13` |
| `AI_OPS` | ML Models (4) | `ML_REVENUE_ANOMALY_MODEL`, `ML_SHIPMENT_DELAY_ANOMALY_MODEL`, `ML_REVENUE_FORECAST_MODEL`, `ML_DEMAND_FORECAST_MODEL` | `step_13` |
| `AI_OPS` | ML Output Tables (4) | `ML_REVENUE_ANOMALIES`, `ML_SHIPMENT_ANOMALIES`, `ML_REVENUE_FORECAST_30D`, `ML_DEMAND_FORECAST_30D` | `step_13` |
| `AI_OPS` | Procedure | `SP_RUN_ML_ANOMALY_AND_FORECAST` | `step_13` |
| `AI_OPS` | Event Table & DMF | `COCO_EVENT_TABLE`, `DMF_SCD2_SINGLE_CURRENT_ROW`, `DQ_OBSERVABILITY_LOG`, `SP_RUN_DQ_OBSERVABILITY_SUMMARY` | `step_14` |
| `AI_OPS` | Alerts (4) | `ALT_PIPELINE_FAILURE`, `ALT_SCHEMA_DRIFT_BREAKING`, `ALT_REVENUE_ANOMALY`, `ALT_DQ_BREACH` | `step_14` |
| `GOVERNANCE` | Tag & Masking | `PII_CLASSIFICATION`, `MASK_PII_EMAIL` | `step_15` |
| Repo Assets | Semantic & UI | `semantic_models/coco_erp_semantic_model.yaml`, `app/streamlit_control_tower.py` | Dev 2 |
