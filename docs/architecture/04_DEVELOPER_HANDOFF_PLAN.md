# 04. Developer Handoff Plan — Parallel Execution Matrix (Zero File Conflicts)

This document assigns strict, mutually exclusive file ownership to **Developer 1**, **Developer 2**, and **Developer 3** so all three agents can implement V2 in parallel on branch `feat/v2-data-ai-platform` with **zero merge conflicts**.

---

## 1. Strict File Ownership Split

| Developer Agent | Scope | Owned Files (Exclusive Write Access) | Prohibited Files (Read-Only Reference) |
|---|---|---|---|
| **Developer 1**<br>*(Core Data Engineering)* | Non-destructive DDL, Control Plane, 10 ERP Tables, Dynamic Tables, Hardened Drift & SCD2 Procs, Serverless Task Graph, Verification Suite | **Delete**: `sql/01_phase2_control_plane.sql`<br>**Edit**:<br>- `sql/step_01_database_and_schemas.sql`<br>- `sql/step_03_control_plane_tables.sql`<br>- `sql/step_04_source_erp_tables.sql`<br>- `sql/step_05_source_seed_data.sql`<br>- `sql/step_06_cdc_streams.sql`<br>- `sql/step_07_target_mart_tables.sql`<br>- `sql/step_08_schema_drift_procedure.sql`<br>- `sql/step_09_scd2_merge_procedure.sql`<br>- `sql/step_10_automated_tasks.sql`<br>- `sql/step_11_verification_and_test.sql` | `step_00`, `step_02`, `step_12`–`step_15`, `semantic_models/`, `app/`, `.github/`, `.sqlfluff`, `.gitignore` |
| **Developer 2**<br>*(Cortex AI, ML, Observability & App)* | Cortex AI SQL Enrichment, Cortex Search, ML Anomaly & Forecasting, Event Table, DMFs, Alerts, Cortex Analyst YAML, Streamlit AI Control Tower | **Create**:<br>- `sql/step_12_cortex_ai_enrichment.sql`<br>- `sql/step_13_ml_anomaly_and_forecasting.sql`<br>- `sql/step_14_data_quality_dmf_and_observability.sql`<br>- `semantic_models/coco_erp_semantic_model.yaml`<br>- `app/streamlit_control_tower.py`<br>- `app/environment.yml` | `step_00`–`step_11`, `step_15`, `.github/`, `.sqlfluff`, `.gitignore` |
| **Developer 3**<br>*(Security, Governance & CI/CD)* | Admin Bootstrap, Alert Config (replacing V1 `step_02`), PII Tags & Masking, Append-Only Audit Grants, Hardened PR-CI & Prod Deploy Workflows, Linting Config | **Create / Edit**:<br>- `sql/step_00_admin_bootstrap.sql`<br>- `sql/step_02_notification_integration.sql`<br>- `sql/step_15_governance_and_masking.sql`<br>- `.github/workflows/pr-ci.yml`<br>- `.github/workflows/deploy.yml`<br>- `.sqlfluff`<br>- `.gitignore` | `step_01`, `step_03`–`step_14`, `semantic_models/`, `app/` |

---

## 2. Shared Interface Contracts (Cross-Developer Dependencies)

All developers MUST use these exact names from `02_DATA_AND_AI_SPEC.md` and `03_SECURITY_AND_CICD_SPEC.md`:

1. **Schemas created by Dev 1 (`step_01`)**: `SOURCE_ERP`, `TARGET_MART`, `OPENFLOW_CTL`, `AI_OPS`, `GOVERNANCE` (inside `COCO_DB`).
2. **Alert Config created by Dev 3 (`step_02`)**: `OPENFLOW_CTL.ALERT_CONFIG` (`config_id`, `alert_category`, `channel_type`, `notification_integration`, `recipient_target`, `is_enabled`, `updated_at`) — read by Dev 1 (`step_08`) and Dev 2 (`step_14`).
3. **Audit & Registry Tables created by Dev 1 (`step_03`)**:
   - `OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY`
   - `OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG`
   - `OPENFLOW_CTL.PIPELINE_RUN_AUDIT` — written by Dev 1 (`step_08`, `step_09`) and Dev 2 (`step_12`, `step_13`, `step_14`); locked to append-only by Dev 3 (`step_15`).
4. **Target Mart Objects created by Dev 1 (`step_07`)**:
   - `TARGET_MART.DIM_CUSTOMERS_SCD2`, `TARGET_MART.FACT_ORDERS`
   - `TARGET_MART.DT_DIM_CUSTOMERS_SCD2`, `TARGET_MART.DT_FACT_ORDERS`, `TARGET_MART.DT_DIM_PRODUCTS`, `TARGET_MART.DT_FACT_SHIPMENTS`, `TARGET_MART.DT_INVENTORY_HEALTH`
   - Consumed by Dev 2 (`step_12`, `step_13`, `step_14`, `coco_erp_semantic_model.yaml`, `streamlit_control_tower.py`) and tagged/masked by Dev 3 (`step_15`).
5. **AI/ML/DQ Procedures created by Dev 2 (`step_12`, `step_13`, `step_14`)**:
   - `AI_OPS.SP_RUN_CORTEX_ENRICHMENT()`
   - `AI_OPS.SP_RUN_ML_ANOMALY_AND_FORECAST()`
   - `AI_OPS.SP_RUN_DQ_OBSERVABILITY_SUMMARY()`
   - Invoked by Dev 1's Serverless Task Graph in `step_10_automated_tasks.sql`.
6. **Integrations & Roles created by Dev 3 (`step_00`)**:
   - Integrations: `COCO_EMAIL_INT`, `COCO_WEBHOOK_INT`
   - Roles: `COCO_DEPLOY_ROLE`, `COCO_TASK_ROLE`, `COCO_AI_ROLE`, `COCO_ANALYST_ROLE`, `COCO_PII_READER`

---

## 3. Developer Checklists (Definition of Done)

### Developer 1 Checklist
- [ ] Delete stray `sql/01_phase2_control_plane.sql`.
- [ ] `step_01`: Create `COCO_DB` and all 5 schemas (`SOURCE_ERP`, `TARGET_MART`, `OPENFLOW_CTL`, `AI_OPS`, `GOVERNANCE`) with `IF NOT EXISTS`.
- [ ] `step_03`: `CREATE TABLE IF NOT EXISTS` for `PIPELINE_TABLE_REGISTRY` (with `load_strategy`, `business_key_cols`, `tracked_cols`, `last_ddl_sync_ts`, `ddl_sync_hash`), `SCHEMA_DRIFT_AUDIT_LOG`, `PIPELINE_RUN_AUDIT`.
- [ ] `step_04`: All 10 `SOURCE_ERP` tables converted to `CREATE TABLE IF NOT EXISTS`.
- [ ] `step_05`: Idempotent `MERGE`-based seed data for all 10 tables with 45+ days of historical orders/shipments for ML models.
- [ ] `step_06`: `CHANGE_TRACKING = TRUE` on all 10 `SOURCE_ERP` tables + `CREATE STREAM IF NOT EXISTS STR_CUSTOMERS` (no unconsumed streams).
- [ ] `step_07`: Non-destructive `DIM_CUSTOMERS_SCD2` (with `is_deleted`, `row_hash`), `FACT_ORDERS`, all 5 Dynamic Tables (`DT_DIM_CUSTOMERS_SCD2`, `DT_FACT_ORDERS`, `DT_DIM_PRODUCTS`, `DT_FACT_SHIPMENTS`, `DT_INVENTORY_HEALTH`), and idempotent `MERGE` into `PIPELINE_TABLE_REGISTRY`.
- [ ] `step_08`: Hardened `SP_SYNC_SCHEMA_DRIFT` & `SP_SYNC_ALL_REGISTERED_DRIFT` (`EXECUTE AS CALLER`, regex + registry allowlist, double-quoted identifiers, full precision/scale/length preservation, `ADD_COLUMN` + `DROP_COLUMN_ALERT` + `TYPE_CHANGE_ALERT`, updates registry hash/ts, reads `ALERT_CONFIG`, `EXCEPTION` handler, zero hardcoded email).
- [ ] `step_09`: Complete `SP_MERGE_DIM_CUSTOMERS` (`EXECUTE AS CALLER`, single `v_now`, `IS DISTINCT FROM`, hard `DELETE` expiration, dynamic drifted-column propagation, atomic transaction, audit logging, idempotent initial load).
- [ ] `step_10`: Serverless Task Graph (`USER_TASK_MANAGED_INITIAL_WAREHOUSE_SIZE = 'XSMALL'`, `TASK_AUTO_RETRY_ATTEMPTS = 2`, `ERROR_INTEGRATION = COCO_WEBHOOK_INT`) chaining `TSK_ROOT_DRIFT_CHECK` → `TSK_MERGE_DIM_CUSTOMERS` → `TSK_CORTEX_AI_ENRICHMENT` → `TSK_ML_ANOMALY_AND_FORECAST` → `TSK_DQ_OBSERVABILITY_CHECK`, plus `TSK_DAILY_ML_FORECAST_REFRESH`, resumed cleanly in leaf-to-root order (`SYSTEM$TASK_DEPENDENTS_ENABLE`).
- [ ] `step_11`: Non-destructive assertion-based verification script testing SCD2 INSERT/UPDATE/no-op/DELETE, schema drift propagation + drifted column merge, and cleanup/rollback guidance for PR clone CI.

### Developer 2 Checklist
- [ ] `step_12`: `AI_CUSTOMER_INTELLIGENCE` (`COMPLETE` + `CLASSIFY_TEXT`), `AI_ORDER_RISK_CLASSIFICATION` (`CLASSIFY_TEXT`), `AI_CATALOG_EMBEDDINGS` (`EMBED_TEXT_768`), `TARGET_MART.COCO_CATALOG_SEARCH_SVC`, and `AI_OPS.SP_RUN_CORTEX_ENRICHMENT()` (`EXECUTE AS CALLER`).
- [ ] `step_13`: Time-series views, `SNOWFLAKE.ML.ANOMALY_DETECTION` (revenue & shipment delays), `SNOWFLAKE.ML.FORECAST` (30-day revenue & product demand), output tables, and `AI_OPS.SP_RUN_ML_ANOMALY_AND_FORECAST()` (`EXECUTE AS CALLER`).
- [ ] `step_14`: `AI_OPS.COCO_EVENT_TABLE`, custom `DMF_SCD2_SINGLE_CURRENT_ROW`, system DMF attachments (`DUPLICATE_COUNT`, `NULL_COUNT`, `FRESHNESS`), `DQ_OBSERVABILITY_LOG`, `SP_RUN_DQ_OBSERVABILITY_SUMMARY()`, and 4 Snowflake Alerts reading `OPENFLOW_CTL.ALERT_CONFIG`.
- [ ] `semantic_models/coco_erp_semantic_model.yaml`: Complete Cortex Analyst semantic model covering all 5 `TARGET_MART` Dynamic Tables with measures, dimensions, relationships, and verified queries.
- [ ] `app/streamlit_control_tower.py` & `app/environment.yml`: 5-tab Streamlit in Snowflake Control Tower with parameterized queries (zero SQLi) covering Pipeline Health/DQ, SCD2 History, Drift Audit, ML Anomalies/Forecasts, and Cortex AI Assistant.

### Developer 3 Checklist
- [ ] `step_00_admin_bootstrap.sql`: One-time admin script creating 5 roles, role hierarchy, `COCO_EMAIL_INT`, `COCO_WEBHOOK_INT`, `CORTEX_USER` / `EXECUTE TASK` / `APPLY MASKING POLICY` / `APPLY TAG` grants, and Event Table account attachment.
- [ ] `step_02_notification_integration.sql`: Non-privileged (`COCO_DEPLOY_ROLE`) creation of `OPENFLOW_CTL.ALERT_CONFIG` + idempotent `MERGE` of default ops alert routes (zero `ACCOUNTADMIN`, zero hardcoded personal email).
- [ ] `step_15_governance_and_masking.sql`: `GOVERNANCE.PII_CLASSIFICATION` tag, `GOVERNANCE.MASK_PII_EMAIL` policy applied to all 4 email columns, RBAC object grants, and append-only audit table grants.
- [ ] `.github/workflows/pr-ci.yml`: `sqlfluff` lint, static security/anti-pattern checks, YAML/Python validation, Zero-Copy PR `CLONE` deploy + `step_11` test + `if: always()` teardown.
- [ ] `.github/workflows/deploy.yml`: `environment: production`, Key-Pair JWT auth (no password), 40-char SHA-pinned actions, step-scoped `env:`, explicit ordered script array (excluding `step_00`, `step_05`, `step_11`, running `step_10` last).
- [ ] `.sqlfluff` & `.gitignore`: Snowflake dialect config and clean repo hygiene.
