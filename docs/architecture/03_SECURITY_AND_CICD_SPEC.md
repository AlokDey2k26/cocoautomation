# 03. Security, Governance & CI/CD Specification — COCO Platform (V2)

This document defines the exact RBAC model, Data Governance policies, SQL Injection defenses, and hardened GitHub Actions CI/CD workflows that remediate all **13 V1 security vulnerabilities**.

---

## 1. Separation of Privileges: Admin Bootstrap vs. Routine CI/CD

- **One-Time Admin Bootstrap (`sql/step_00_admin_bootstrap.sql`)**:
  - Executed manually (or via dedicated break-glass admin workflow) by `ACCOUNTADMIN` / `SECURITYADMIN` **never** by routine `deploy.yml`.
  - Creates the 5 least-privilege roles, grants role hierarchy, creates `COCO_EMAIL_INT` (EMAIL) and `COCO_WEBHOOK_INT` (WEBHOOK — Slack/Teams/PagerDuty), creates `COCO_DB` (if not exists) & transfers ownership of schemas/objects to `COCO_DEPLOY_ROLE`, grants `EXECUTE TASK` and `EXECUTE MANAGED TASK` to `COCO_TASK_ROLE`, grants `SNOWFLAKE.CORTEX_USER` database role to `COCO_AI_ROLE` and `COCO_TASK_ROLE`, grants `APPLY MASKING POLICY` and `APPLY TAG` to `COCO_DEPLOY_ROLE`, and configures the account Event Table (`AI_OPS.COCO_EVENT_TABLE`).
- **Non-Privileged Alert Config (`sql/step_02_notification_integration.sql`)**:
  - Replaces the V1 `USE ROLE ACCOUNTADMIN` script.
  - Runs as `COCO_DEPLOY_ROLE` in CI/CD.
  - Creates `OPENFLOW_CTL.ALERT_CONFIG` (`CREATE TABLE IF NOT EXISTS`) and idempotently `MERGE`s default alert routing entries (using non-PII ops placeholders such as `data-platform-alerts@example.com` and `COCO_WEBHOOK_INT`).

---

## 2. Role-Based Access Control (RBAC) Matrix

Role hierarchy: `SYSADMIN` ← `COCO_DEPLOY_ROLE`; `COCO_ANALYST_ROLE` ← `COCO_PII_READER`; `COCO_AI_ROLE` → `COCO_TASK_ROLE`.

| Role | Purpose | `SOURCE_ERP` | `TARGET_MART` | `OPENFLOW_CTL` | `AI_OPS` | `GOVERNANCE` | Account / Snowflake Roles |
|---|---|---|---|---|---|---|---|
| **`COCO_DEPLOY_ROLE`** | CI/CD deployment owner | `OWNERSHIP` / DDL | `OWNERSHIP` / DDL | `OWNERSHIP` / DDL | `OWNERSHIP` / DDL | `OWNERSHIP` / DDL | `APPLY MASKING POLICY`, `APPLY TAG`, `USAGE` on `COCO_EMAIL_INT` & `COCO_WEBHOOK_INT` |
| **`COCO_TASK_ROLE`** | Automated Serverless Task Graph execution | `SELECT`, `ALTER` (stream/CT) | `SELECT`, `INSERT`, `UPDATE`, `ALTER` (drift) | `USAGE`, `SELECT`, `INSERT` (audit **append-only** — NO `UPDATE`/`DELETE`/`TRUNCATE`), `UPDATE` on `PIPELINE_TABLE_REGISTRY` | `USAGE`, `SELECT`, `INSERT`, `UPDATE`, `CREATE MODEL` | `USAGE` | `EXECUTE TASK`, `EXECUTE MANAGED TASK`, `EXECUTE ALERT`, `SNOWFLAKE.CORTEX_USER`, `USAGE` on Integrations |
| **`COCO_AI_ROLE`** | Cortex AI/ML, Cortex Search, Cortex Analyst, Streamlit | None | `SELECT` on all tables/DTs, `USAGE` on `COCO_CATALOG_SEARCH_SVC` | `SELECT` on audit/registry views | `SELECT`, `INSERT`, `UPDATE` on AI/ML tables | None | `SNOWFLAKE.CORTEX_USER` |
| **`COCO_ANALYST_ROLE`** | BI / Business Users (masked PII) | None | `SELECT` on all tables/DTs & `COCO_CATALOG_SEARCH_SVC` | `SELECT` on `PIPELINE_RUN_AUDIT` | `SELECT` on AI/ML tables | None | `SNOWFLAKE.CORTEX_USER` (for Cortex Analyst) |
| **`COCO_PII_READER`** | Authorized Compliance / Support (cleartext PII) | `SELECT` (as needed) | Inherits `COCO_ANALYST_ROLE` | Inherits `COCO_ANALYST_ROLE` | Inherits `COCO_ANALYST_ROLE` | Exempt from `MASK_PII_EMAIL` | None |

### Append-Only Audit Enforcement (`sql/step_15_governance_and_masking.sql`)
- `OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG` and `OPENFLOW_CTL.PIPELINE_RUN_AUDIT`:
  - `COCO_TASK_ROLE` receives **only** `SELECT, INSERT` — explicitly **no** `UPDATE`, `DELETE`, or `TRUNCATE`.
  - `COCO_ANALYST_ROLE` and `COCO_AI_ROLE` receive **only** `SELECT`.

---

## 3. PII Governance & Dynamic Data Masking (`sql/step_15_governance_and_masking.sql`)

### 3.1 Object Tag
```sql
CREATE TAG IF NOT EXISTS COCO_DB.GOVERNANCE.PII_CLASSIFICATION
  ALLOWED_VALUES 'EMAIL', 'CONTACT', 'NONE'
  COMMENT = 'Data classification tag for PII governance';
```

### 3.2 Dynamic Data Masking Policy
```sql
CREATE OR ALTER MASKING POLICY COCO_DB.GOVERNANCE.MASK_PII_EMAIL
  AS (val VARCHAR) RETURNS VARCHAR ->
  CASE
    WHEN IS_ROLE_IN_SESSION('COCO_PII_READER') OR CURRENT_ROLE() IN ('ACCOUNTADMIN') THEN val
    WHEN val IS NULL THEN NULL
    ELSE REGEXP_REPLACE(val, '^[^@]+', '***')
  END;
```

### 3.3 Tag & Policy Attachments
Bind `MASK_PII_EMAIL` directly to tag `PII_CLASSIFICATION` (or attach explicitly to all 4 PII columns for deterministic enforcement across tables and Dynamic Tables):
1. `COCO_DB.SOURCE_ERP.CUSTOMERS.email` (`TAG PII_CLASSIFICATION = 'EMAIL'`)
2. `COCO_DB.SOURCE_ERP.SUPPLIERS.contact_email` (`TAG PII_CLASSIFICATION = 'EMAIL'`)
3. `COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2.email` (`TAG PII_CLASSIFICATION = 'EMAIL'`)
4. `COCO_DB.TARGET_MART.DT_DIM_CUSTOMERS_SCD2.email` (`TAG PII_CLASSIFICATION = 'EMAIL'`)

---

## 4. SQL Injection & Stored Procedure Hardening

All stored procedures (`SP_SYNC_SCHEMA_DRIFT`, `SP_SYNC_ALL_REGISTERED_DRIFT`, `SP_MERGE_DIM_CUSTOMERS`, `SP_RUN_CORTEX_ENRICHMENT`, `SP_RUN_ML_ANOMALY_AND_FORECAST`, `SP_RUN_DQ_OBSERVABILITY_SUMMARY`) MUST enforce:
1. **`EXECUTE AS CALLER`** (zero owner privilege escalation).
2. **Strict Identifier Validation**: Any dynamic identifier passed to `EXECUTE IMMEDIATE` MUST pass `REGEXP_LIKE(ident, '^[A-Za-z_][A-Za-z0-9_]{0,127}$')`.
3. **Registry Allowlisting**: `SP_SYNC_SCHEMA_DRIFT` MUST verify `(UPPER(SRC_TABLE), UPPER(TGT_TABLE))` exists in `OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY` with `is_active = TRUE`.
4. **Double-Quoted Escaping**: Every dynamic identifier interpolated into DDL/DML is wrapped in double quotes with internal `"` escaped (`'"' || REPLACE(ident, '"', '""') || '"'`).
5. **Streamlit Parameterization**: `app/streamlit_control_tower.py` MUST use Snowpark `session.sql(query, params=[...])` bind parameters for all user-supplied filters/inputs — never string interpolation.

---

## 5. Hardened GitHub Actions CI/CD Workflows

### 5.1 Shared Security Standards
- **Authentication**: RSA Key-Pair JWT (`SNOWFLAKE_AUTHENTICATOR: SNOWFLAKE_JWT`, `SNOWFLAKE_PRIVATE_KEY_RAW` via GitHub Secrets) or Snowflake OIDC Workload Identity Federation — **zero `SNOWFLAKE_PASSWORD`**.
- **SHA-Pinned Actions**: Every `uses:` MUST pin to an immutable 40-character commit SHA with version comment:
  - `actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683 # v4.2.2`
  - `actions/setup-python@a26af69be951a213d495a4c3e4e4022e16d87065 # v5.6.0`
  - `snowflakedb/snowflake-actions@<verified-40-char-sha>` (or `pip install snowflake-cli` pinned version in `setup-python` for verifiable supply-chain security)
- **Step-Scoped `env:`**: Never put Snowflake secrets in top-level workflow `env:`; inject them **only** into the specific `run:` steps that invoke `snow sql`.
- **Least-Privilege `permissions:`**: `contents: read` at workflow level (and `id-token: write` only on OIDC job if enabled).

### 5.2 Pull Request CI (`.github/workflows/pr-ci.yml`)
Triggered on `pull_request` targeting `main`:
1. **Static Lint & Security Scan Job (`lint-and-security`)**:
   - Runs `sqlfluff lint sql/ --dialect snowflake` (configured via `.sqlfluff`).
   - Runs automated guard checks failing the build if:
     - Any production SQL (`step_01`–`step_15`) contains `USE ROLE ACCOUNTADMIN`
     - Any stateful table/stream/integration DDL uses `CREATE OR REPLACE TABLE` / `CREATE OR REPLACE STREAM`
     - Any hardcoded personal email address appears in `sql/`
     - Stray `sql/01_phase2_control_plane.sql` exists
   - Validates `semantic_models/coco_erp_semantic_model.yaml` YAML syntax and `app/streamlit_control_tower.py` Python syntax (`py_compile` / `ruff`).
2. **Zero-Copy PR Clone & Integration Test Job (`pr-clone-test`)**:
   - Creates ephemeral zero-copy clone: `CREATE DATABASE IF NOT EXISTS COCO_DB_PR_${{ github.event.pull_request.number }} CLONE COCO_DB;`
   - Runs the ordered deployment scripts against `COCO_DB_PR_<PR_NUM>`, seeds test data (`step_05`), and runs `step_11_verification_and_test.sql` assertions.
   - Always (`if: always()`) drops `DROP DATABASE IF EXISTS COCO_DB_PR_${{ github.event.pull_request.number }};` in teardown.

### 5.3 Production Deployment (`.github/workflows/deploy.yml`)
Triggered on `push` to `main` or `workflow_dispatch`:
- `environment: production` (enforces manual approval gate & production-scoped secrets).
- `concurrency: { group: snowflake-deploy-prod, cancel-in-progress: false }`.
- **Explicit Ordered Script Array** (NO wildcard `ls` globs; explicitly excludes `step_00`, `step_05`, `step_11`):
  ```bash
  SCRIPTS=(
    "sql/step_01_database_and_schemas.sql"
    "sql/step_02_notification_integration.sql"
    "sql/step_03_control_plane_tables.sql"
    "sql/step_04_source_erp_tables.sql"
    "sql/step_06_cdc_streams.sql"
    "sql/step_07_target_mart_tables.sql"
    "sql/step_08_schema_drift_procedure.sql"
    "sql/step_09_scd2_merge_procedure.sql"
    "sql/step_12_cortex_ai_enrichment.sql"
    "sql/step_13_ml_anomaly_and_forecasting.sql"
    "sql/step_14_data_quality_dmf_and_observability.sql"
    "sql/step_15_governance_and_masking.sql"
    "sql/step_10_automated_tasks.sql"
  )
  ```
  > Running `step_10_automated_tasks.sql` last ensures all procedures (`step_08`, `step_09`, `step_12`, `step_13`, `step_14`), Dynamic Tables (`step_07`), and governance policies (`step_15`) exist before tasks are created and resumed.
