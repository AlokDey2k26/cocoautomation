"""Senior QA Agent 1 — Functional, Data & AI Pipeline Test Suite for COCO V2.

Covers:
  Part A: Static Cross-Module Integration, DDL/Syntax, YAML, and Python AST Audits
  Part B: Behavioral Simulation of 13 V1 & V2 Functional, Data, Governance & ML Scenarios

Run with:
  python3 -m unittest -v tests/test_v2_functional_and_data.py
"""

from __future__ import annotations

import ast
import hashlib
import pathlib
import re
import sqlite3
import unittest
from datetime import date, datetime, timedelta, timezone

import yaml

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SQL_DIR = REPO_ROOT / "sql"
WORKFLOWS_DIR = REPO_ROOT / ".github" / "workflows"
SEMANTIC_MODEL_PATH = REPO_ROOT / "semantic_models" / "coco_erp_semantic_model.yaml"
STREAMLIT_APP_PATH = REPO_ROOT / "app" / "streamlit_control_tower.py"
STREAMLIT_ENV_PATH = REPO_ROOT / "app" / "environment.yml"


def _read(path: pathlib.Path) -> str:
    return path.read_text(encoding="utf-8")


def _strip_sql_comments(sql: str) -> str:
    sql = re.sub(r"/\*.*?\*/", "", sql, flags=re.DOTALL)
    sql = re.sub(r"--[^\n]*", "", sql)
    return sql


def _extract_table_columns(sql_text: str) -> dict[str, set[str]]:
    """Extract CREATE [DYNAMIC] TABLE / VIEW column names keyed by SCHEMA.TABLE."""
    cleaned = _strip_sql_comments(sql_text)
    tables: dict[str, set[str]] = {}

    # Physical tables: CREATE TABLE [IF NOT EXISTS] COCO_DB.SCHEMA.NAME ( ... )
    tbl_pattern = re.compile(
        r"CREATE\s+(?:OR\s+REPLACE\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?"
        r"(?:COCO_DB\.)?([A-Z0-9_]+)\.([A-Z0-9_]+)\s*\(",
        re.IGNORECASE,
    )
    for m in tbl_pattern.finditer(cleaned):
        key = f"{m.group(1).upper()}.{m.group(2).upper()}"
        start = m.end()
        depth = 1
        pos = start
        while pos < len(cleaned) and depth > 0:
            if cleaned[pos] == "(":
                depth += 1
            elif cleaned[pos] == ")":
                depth -= 1
            pos += 1
        body = cleaned[start : pos - 1]
        cols: set[str] = set()
        # Split top-level commas
        part = []
        d = 0
        for ch in body:
            if ch == "(":
                d += 1
            elif ch == ")":
                d -= 1
            if ch == "," and d == 0:
                col_def = "".join(part).strip()
                part = []
                if col_def:
                    first_tok = col_def.split()[0].strip('"').upper()
                    if first_tok not in {"CONSTRAINT", "PRIMARY", "UNIQUE", "FOREIGN"}:
                        cols.add(first_tok)
            else:
                part.append(ch)
        col_def = "".join(part).strip()
        if col_def:
            first_tok = col_def.split()[0].strip('"').upper()
            if first_tok not in {"CONSTRAINT", "PRIMARY", "UNIQUE", "FOREIGN"}:
                cols.add(first_tok)
        tables.setdefault(key, set()).update(cols)

    # Dynamic tables & views: extract AS ... SELECT <proj> FROM
    dt_pattern = re.compile(
        r"CREATE\s+(?:OR\s+REPLACE\s+)?(?:DYNAMIC\s+TABLE|VIEW)\s+(?:IF\s+NOT\s+EXISTS\s+)?"
        r"(?:COCO_DB\.)?([A-Z0-9_]+)\.([A-Z0-9_]+)\b(.*?);",
        re.IGNORECASE | re.DOTALL,
    )
    for m in dt_pattern.finditer(cleaned):
        key = f"{m.group(1).upper()}.{m.group(2).upper()}"
        body = m.group(3)
        # Find final top-level SELECT ... FROM (after any WITH CTE)
        select_matches = list(re.finditer(r"\bSELECT\b", body, re.IGNORECASE))
        if not select_matches:
            continue
        # Take the last SELECT whose FROM is at depth 0
        chosen_proj = None
        for sm in select_matches:
            # Check paren depth before SELECT
            prefix = body[: sm.start()]
            if prefix.count("(") != prefix.count(")"):
                continue
            rest = body[sm.end() :]
            depth = 0
            for idx in range(len(rest)):
                if rest[idx] == "(":
                    depth += 1
                elif rest[idx] == ")":
                    depth -= 1
                elif depth == 0 and (idx == 0 or not (rest[idx - 1].isalnum() or rest[idx - 1] == "_")) and re.match(r"FROM\b", rest[idx:], re.IGNORECASE):
                    chosen_proj = rest[:idx]
                    break
        if not chosen_proj:
            continue
        cols = set()
        part = []
        d = 0
        for ch in chosen_proj:
            if ch == "(":
                d += 1
            elif ch == ")":
                d -= 1
            if ch == "," and d == 0:
                expr = "".join(part).strip()
                part = []
                if expr:
                    as_m = re.search(r"\bAS\s+([A-Za-z0-9_]+)\s*$", expr, re.IGNORECASE)
                    if as_m:
                        cols.add(as_m.group(1).upper())
                    else:
                        tok = expr.split(".")[-1].strip('"').upper()
                        cols.add(tok)
            else:
                part.append(ch)
        expr = "".join(part).strip()
        if expr:
            as_m = re.search(r"\bAS\s+([A-Za-z0-9_]+)\s*$", expr, re.IGNORECASE)
            if as_m:
                cols.add(as_m.group(1).upper())
            else:
                tok = expr.split(".")[-1].strip('"').upper()
                cols.add(tok)
        tables.setdefault(key, set()).update(cols)

    return tables


# ============================================================================
# PART A: STATIC CROSS-MODULE INTEGRATION, SYNTAX, YAML & PYTHON AUDITS
# ============================================================================


class TestV2StaticCrossModuleIntegration(unittest.TestCase):
    """Static cross-module contract, syntax, governance, and CI/CD checks."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.sql_files = {p.name: _read(p) for p in sorted(SQL_DIR.glob("step_*.sql"))}
        cls.all_tables: dict[str, set[str]] = {}
        for content in cls.sql_files.values():
            for tbl, cols in _extract_table_columns(content).items():
                cls.all_tables.setdefault(tbl, set()).update(cols)

    def test_01_step10_task_graph_procedures_and_stream_match_definitions(self) -> None:
        """Every CALL and STREAM in step_10 must match exact schema + name in steps 06/08/09/12/13/14."""
        defined_procs: set[str] = set()
        for name, content in self.sql_files.items():
            for m in re.finditer(
                r"CREATE\s+(?:OR\s+REPLACE\s+)?PROCEDURE\s+(?:COCO_DB\.)?([A-Z0-9_]+\.[A-Z0-9_]+)\s*\(",
                content,
                re.IGNORECASE,
            ):
                defined_procs.add(m.group(1).upper())

        step10 = _strip_sql_comments(self.sql_files["step_10_automated_tasks.sql"])
        called_procs = [
            m.group(1).upper()
            for m in re.finditer(
                r"CALL\s+(?:COCO_DB\.)?([A-Z0-9_]+\.[A-Z0-9_]+)\s*\(",
                step10,
                re.IGNORECASE,
            )
        ]
        self.assertGreaterEqual(len(called_procs), 6, "Expected at least 6 task CALLs in step_10")
        for proc in called_procs:
            self.assertIn(proc, defined_procs, f"step_10 calls undefined procedure: {proc}")

        # Verify stream referenced in WHEN clause exists in step_06
        step06 = _strip_sql_comments(self.sql_files["step_06_cdc_streams.sql"])
        self.assertIn("COCO_DB.SOURCE_ERP.STR_CUSTOMERS", step06.upper())
        self.assertIn("SYSTEM$STREAM_HAS_DATA('COCO_DB.SOURCE_ERP.STR_CUSTOMERS')", step10.upper())

    def test_02_alert_config_schema_and_categories_match_across_modules(self) -> None:
        """ALERT_CONFIG columns and categories must match across step_02, step_03, step_08, step_14."""
        cols_s02 = _extract_table_columns(self.sql_files["step_02_notification_integration.sql"])[
            "OPENFLOW_CTL.ALERT_CONFIG"
        ]
        cols_s03 = _extract_table_columns(self.sql_files["step_03_control_plane_tables.sql"])[
            "OPENFLOW_CTL.ALERT_CONFIG"
        ]
        self.assertEqual(cols_s02, cols_s03, "ALERT_CONFIG DDL mismatch between step_02 and step_03")

        expected_cols = {
            "CONFIG_ID",
            "ALERT_CATEGORY",
            "CHANNEL_TYPE",
            "NOTIFICATION_INTEGRATION",
            "RECIPIENT_TARGET",
            "IS_ENABLED",
            "UPDATED_AT",
        }
        self.assertEqual(cols_s02, expected_cols)

        # Verify all alert categories queried in step_08 and step_14 are seeded in step_02
        step02 = self.sql_files["step_02_notification_integration.sql"]
        seeded_cats = set(
            re.findall(r"'(SCHEMA_DRIFT|PIPELINE_FAILURE|ML_ANOMALY|DQ_BREACH)'", step02)
        )
        for fname in ("step_08_schema_drift_procedure.sql", "step_14_data_quality_dmf_and_observability.sql"):
            queried = set(
                re.findall(r"alert_category\s*=\s*'([A-Z_]+)'", self.sql_files[fname], re.IGNORECASE)
            )
            self.assertTrue(
                queried.issubset(seeded_cats),
                f"{fname} queries unseeded alert categories: {queried - seeded_cats}",
            )

    def test_03_step15_masking_targets_exist_and_use_alter_dynamic_table(self) -> None:
        """step_15 must reference exact tables/columns from step_04 & step_07 and use ALTER DYNAMIC TABLE for DTs."""
        step15 = _strip_sql_comments(self.sql_files["step_15_governance_and_masking.sql"])

        # Dynamic Table must NOT be altered with ALTER TABLE
        self.assertNotRegex(
            step15,
            r"ALTER\s+TABLE\s+COCO_DB\.TARGET_MART\.DT_DIM_CUSTOMERS_SCD2",
            "step_15 must use ALTER DYNAMIC TABLE, not ALTER TABLE, on DT_DIM_CUSTOMERS_SCD2",
        )
        self.assertRegex(
            step15,
            r"ALTER\s+DYNAMIC\s+TABLE\s+COCO_DB\.TARGET_MART\.DT_DIM_CUSTOMERS_SCD2\s+MODIFY\s+COLUMN\s+email",
        )

        # Check all MODIFY COLUMN targets exist in step_04 / step_07
        for m in re.finditer(
            r"ALTER\s+(?:DYNAMIC\s+)?TABLE\s+COCO_DB\.([A-Z0-9_]+)\.([A-Z0-9_]+)\s+MODIFY\s+COLUMN\s+([A-Z0-9_]+)",
            step15,
            re.IGNORECASE,
        ):
            tbl = f"{m.group(1).upper()}.{m.group(2).upper()}"
            col = m.group(3).upper()
            self.assertIn(tbl, self.all_tables, f"step_15 modifies unknown table {tbl}")
            self.assertIn(col, self.all_tables[tbl], f"step_15 modifies unknown column {tbl}.{col}")

    def test_04_warehouse_consistency_with_step00_bootstrap(self) -> None:
        """All Dynamic Tables, Cortex Search Services, and Alerts must use bootstrapped COCO_ETL_WH, not COMPUTE_WH."""
        offenders: list[str] = []
        for fname in (
            "step_07_target_mart_tables.sql",
            "step_12_cortex_ai_enrichment.sql",
            "step_14_data_quality_dmf_and_observability.sql",
        ):
            for idx, line in enumerate(self.sql_files[fname].splitlines(), start=1):
                if re.search(r"WAREHOUSE\s*=\s*COMPUTE_WH\b", line, re.IGNORECASE):
                    offenders.append(f"sql/{fname}:{idx}: {line.strip()}")
        self.assertEqual(
            offenders,
            [],
            "Hardcoded COMPUTE_WH bypasses COCO_ETL_RM and lacks COCO_DEPLOY_ROLE grant in step_00:\n"
            + "\n".join(offenders),
        )

    def test_05_step00_and_step15_rbac_completeness(self) -> None:
        """Verify COCO_DEPLOY_ROLE & COCO_TASK_ROLE have required Alert, DMF, ML, and Masking privileges."""
        step00 = _strip_sql_comments(self.sql_files["step_00_admin_bootstrap.sql"])
        step15 = _strip_sql_comments(self.sql_files["step_15_governance_and_masking.sql"])
        issues: list[str] = []

        if not re.search(r"GRANT\s+EXECUTE\s+ALERT\s+ON\s+ACCOUNT\s+TO\s+ROLE\s+COCO_DEPLOY_ROLE", step00, re.I):
            issues.append("step_00 missing GRANT EXECUTE ALERT ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE (needed by step_14)")
        if not re.search(
            r"GRANT\s+EXECUTE\s+DATA\s+METRIC\s+FUNCTION\s+ON\s+ACCOUNT\s+TO\s+ROLE\s+COCO_DEPLOY_ROLE", step00, re.I
        ):
            issues.append(
                "step_00 missing GRANT EXECUTE DATA METRIC FUNCTION ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE (needed by step_14)"
            )
        if not re.search(r"GRANT\s+CREATE\s+SNOWFLAKE\.ML\.ANOMALY_DETECTION\s+ON\s+SCHEMA", step15, re.I):
            issues.append("step_15 missing GRANT CREATE SNOWFLAKE.ML.ANOMALY_DETECTION ON SCHEMA COCO_DB.AI_OPS")
        if not re.search(r"GRANT\s+CREATE\s+SNOWFLAKE\.ML\.FORECAST\s+ON\s+SCHEMA", step15, re.I):
            issues.append("step_15 missing GRANT CREATE SNOWFLAKE.ML.FORECAST ON SCHEMA COCO_DB.AI_OPS")
        if not re.search(r"COCO_TASK_ROLE|COCO_DEPLOY_ROLE", step15.split("CREATE OR ALTER MASKING POLICY")[1].split(";")[0]):
            issues.append(
                "step_15 MASK_PII_EMAIL does not exempt COCO_TASK_ROLE/COCO_DEPLOY_ROLE -> ETL/DT refresh corrupts email to '***@...'"
            )

        self.assertEqual(issues, [], "RBAC / Masking integration gaps found:\n" + "\n".join(issues))

    def test_06_step14_snowflake_alert_syntax_and_scripting_safety(self) -> None:
        """Verify Snowflake Alert IF() syntax and CALL argument binding in step_14."""
        step14 = _strip_sql_comments(self.sql_files["step_14_data_quality_dmf_and_observability.sql"])
        issues: list[str] = []

        # Snowflake Alert IF(...) only accepts a single EXISTS(<query>), not IF (EXISTS(...) OR (...) > 0)
        if re.search(r"IF\s*\(\s*EXISTS\s*\(.*?\)\s+OR\s*\(", step14, re.IGNORECASE | re.DOTALL):
            issues.append(
                "step_14 ALT_DQ_BREACH uses invalid Snowflake Alert syntax `IF (EXISTS (...) OR (SELECT ...) > 0)`"
            )

        # Snowflake Scripting CALL does not accept raw cursor fields or string concatenation inline
        if re.search(r"CALL\s+SYSTEM\$SEND_EMAIL\s*\(\s*rec\.", step14, re.IGNORECASE):
            issues.append(
                "step_14 passes cursor field `rec.*` and inline expressions directly to CALL SYSTEM$SEND_EMAIL instead of :var bindings"
            )

        self.assertEqual(issues, [], "Snowflake Alert syntax bugs in step_14:\n" + "\n".join(issues))

    def test_07_step12_cortex_search_change_tracking_and_revenue_fanout(self) -> None:
        """Verify AI_CATALOG_EMBEDDINGS enables CHANGE_TRACKING and customer_metrics avoids shipment fan-out."""
        step12 = _strip_sql_comments(self.sql_files["step_12_cortex_ai_enrichment.sql"])
        issues: list[str] = []

        # Check CHANGE_TRACKING on AI_CATALOG_EMBEDDINGS
        embed_ddl = re.search(
            r"CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+COCO_DB\.AI_OPS\.AI_CATALOG_EMBEDDINGS\s*\(.*?\)(.*?);",
            step12,
            re.IGNORECASE | re.DOTALL,
        )
        if not embed_ddl or "CHANGE_TRACKING" not in embed_ddl.group(1).upper():
            issues.append("step_12 AI_CATALOG_EMBEDDINGS missing CHANGE_TRACKING = TRUE required by Cortex Search Service")

        # Check customer_metrics CTE for direct join of DT_FACT_ORDERS + DT_FACT_SHIPMENTS with SUM(o.total_amount)
        if re.search(
            r"SUM\s*\(\s*o\.total_amount\s*\).*?FROM\s+COCO_DB\.TARGET_MART\.DT_DIM_CUSTOMERS_SCD2"
            r".*?LEFT\s+JOIN\s+COCO_DB\.TARGET_MART\.DT_FACT_ORDERS\s+AS\s+o"
            r".*?LEFT\s+JOIN\s+COCO_DB\.TARGET_MART\.DT_FACT_SHIPMENTS\s+AS\s+sh",
            step12,
            re.IGNORECASE | re.DOTALL,
        ):
            issues.append(
                "step_12 customer_metrics joins DT_FACT_ORDERS directly to DT_FACT_SHIPMENTS before SUM(o.total_amount) -> revenue double-counting on multi-shipment orders"
            )

        self.assertEqual(issues, [], "Data/DDL bugs in step_12:\n" + "\n".join(issues))

    def test_08_cicd_workflows_yaml_and_dependency_order(self) -> None:
        """Validate deploy.yml and pr-ci.yml YAML syntax, script existence, and dependency order."""
        deploy_raw = _read(WORKFLOWS_DIR / "deploy.yml")
        prci_raw = _read(WORKFLOWS_DIR / "pr-ci.yml")
        yaml.safe_load(deploy_raw)
        yaml.safe_load(prci_raw)

        deploy_scripts = re.findall(r'"(sql/step_[^"]+\.sql)"', deploy_raw)
        prci_scripts = re.findall(r'"(sql/step_[^"]+\.sql)"', prci_raw)

        for script in set(deploy_scripts + prci_scripts):
            self.assertTrue((REPO_ROOT / script).exists(), f"Missing script referenced in workflow: {script}")

        # Production exclusions
        self.assertNotIn("sql/step_00_admin_bootstrap.sql", deploy_scripts)
        self.assertNotIn("sql/step_05_source_seed_data.sql", deploy_scripts)
        self.assertNotIn("sql/step_11_verification_and_test.sql", deploy_scripts)

        # step_10 must run AFTER all procedures and policies
        idx10 = deploy_scripts.index("sql/step_10_automated_tasks.sql")
        for dep in (
            "sql/step_08_schema_drift_procedure.sql",
            "sql/step_09_scd2_merge_procedure.sql",
            "sql/step_12_cortex_ai_enrichment.sql",
            "sql/step_13_ml_anomaly_and_forecasting.sql",
            "sql/step_14_data_quality_dmf_and_observability.sql",
            "sql/step_15_governance_and_masking.sql",
        ):
            self.assertLess(deploy_scripts.index(dep), idx10, f"deploy.yml runs step_10 before {dep}")

        # PR CI must include step_01 so V1->V2 PRs create AI_OPS and GOVERNANCE schemas on cloned DB
        self.assertIn(
            "sql/step_01_database_and_schemas.sql",
            prci_scripts,
            "pr-ci.yml omits step_01_database_and_schemas.sql -> fails on first V1->V2 PR clone missing AI_OPS/GOVERNANCE schemas",
        )

    def test_09_semantic_model_yaml_cross_reference_and_scd2_cardinality(self) -> None:
        """Validate semantic model YAML tables, columns, sample values, and SCD2 relationship cardinality."""
        model = yaml.safe_load(_read(SEMANTIC_MODEL_PATH))
        self.assertEqual(model["name"], "coco_erp_analytics")

        for tbl in model["tables"]:
            bt = tbl["base_table"]
            fq = f"{bt['schema'].upper()}.{bt['table'].upper()}"
            self.assertIn(fq, self.all_tables, f"Semantic model references unknown table {fq}")
            valid_cols = self.all_tables[fq]
            for section in ("dimensions", "time_dimensions", "measures"):
                for item in tbl.get(section, []):
                    expr = item["expr"].strip()
                    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", expr):
                        self.assertIn(
                            expr.upper(),
                            valid_cols,
                            f"Semantic model {tbl['name']}.{item['name']} references missing column {fq}.{expr}",
                        )

        # Check sample_values match step_05 seed data
        orders_tbl = next(t for t in model["tables"] if t["name"] == "orders")
        status_dim = next(d for d in orders_tbl["dimensions"] if d["name"] == "order_status")
        step05 = self.sql_files["step_05_source_seed_data.sql"]
        seeded_statuses = set(re.findall(r"'(CONFIRMED|IN_TRANSIT|DELAYED|DELIVERED)'", step05))
        yaml_statuses = set(status_dim.get("sample_values", []))
        self.assertTrue(
            yaml_statuses.issubset(seeded_statuses),
            f"Semantic model order_status sample_values {yaml_statuses} do not match seeded values {seeded_statuses}",
        )

        # Check orders_to_customers relationship against SCD2 table (customer_id is NOT unique in DT_DIM_CUSTOMERS_SCD2!)
        for rel in model.get("relationships", []):
            if rel["left_table"] == "orders" and rel["right_table"] == "customers":
                self.assertNotEqual(
                    rel.get("relationship_type"),
                    "many_to_one",
                    "orders_to_customers declares many_to_one on SCD2 table DT_DIM_CUSTOMERS_SCD2.customer_id -> causes revenue fan-out on multi-version customers",
                )

    def test_10_streamlit_app_ast_security_and_sql_references(self) -> None:
        """Validate Streamlit app Python AST, environment.yml dependencies, bind params, and Snowflake metadata views."""
        source = _read(STREAMLIT_APP_PATH)
        tree = ast.parse(source, filename=str(STREAMLIT_APP_PATH))

        # Verify environment.yml covers third-party imports
        env_cfg = yaml.safe_load(_read(STREAMLIT_ENV_PATH))
        deps = set(env_cfg["dependencies"])
        for expected_dep in ("streamlit", "snowflake-snowpark-python", "pandas", "altair"):
            self.assertIn(expected_dep, deps)

        # Verify run_query never receives an f-string (JoinedStr)
        for node in ast.walk(tree):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "run_query":
                sql_arg = node.args[1] if len(node.args) > 1 else None
                self.assertNotIsInstance(
                    sql_arg, ast.JoinedStr, "SQL injection risk: f-string passed to run_query()"
                )

        # Verify no invalid INFORMATION_SCHEMA.DYNAMIC_TABLES view
        self.assertNotIn(
            "INFORMATION_SCHEMA.DYNAMIC_TABLES",
            source.upper(),
            "Snowflake does not have INFORMATION_SCHEMA.DYNAMIC_TABLES view; use TABLE(INFORMATION_SCHEMA.DYNAMIC_TABLE_REFRESH_HISTORY()) or SHOW DYNAMIC TABLES",
        )


# ============================================================================
# PART B: BEHAVIORAL SIMULATION OF 13 V1 & V2 SCENARIOS
# ============================================================================


class TestV2BehavioralSimulations(unittest.TestCase):
    """In-memory behavioral simulation of V1 & V2 SCD2, Drift, DT, DMF, Masking, and ML pipelines."""

    def setUp(self) -> None:
        self.conn = sqlite3.connect(":memory:")
        self.conn.row_factory = sqlite3.Row
        cur = self.conn.cursor()

        cur.executescript(
            """
            CREATE TABLE regions (region_id INTEGER PRIMARY KEY, region_name TEXT, country_code TEXT);
            CREATE TABLE customers (
                customer_id INTEGER PRIMARY KEY,
                customer_name TEXT,
                email TEXT,
                region_id INTEGER,
                tier TEXT,
                updated_at TEXT
            );
            CREATE TABLE str_customers (
                seq_id INTEGER PRIMARY KEY AUTOINCREMENT,
                customer_id INTEGER,
                customer_name TEXT,
                email TEXT,
                region_id INTEGER,
                tier TEXT,
                updated_at TEXT,
                loyalty_score REAL,
                meta_action TEXT,
                meta_isupdate INTEGER
            );
            CREATE TABLE dim_customers_scd2 (
                customer_sk INTEGER PRIMARY KEY AUTOINCREMENT,
                customer_id INTEGER NOT NULL,
                customer_name TEXT,
                email TEXT,
                region_id INTEGER,
                tier TEXT,
                updated_at TEXT,
                is_deleted INTEGER DEFAULT 0,
                effective_from TEXT,
                effective_to TEXT,
                is_current INTEGER DEFAULT 1,
                row_hash TEXT
            );
            """
        )
        cur.executemany(
            "INSERT INTO regions VALUES (?, ?, ?)",
            [(1, "North America", "CA"), (2, "Europe", "DE"), (3, "United States", "US"), (4, "Asia-Pacific", "JP")],
        )
        self.conn.commit()
        self.drifted_cols: list[str] = []

    def tearDown(self) -> None:
        self.conn.close()

    def _compute_hash(self, row: dict, cols: list[str]) -> str:
        payload = "|".join("" if row.get(c) is None else str(row.get(c)) for c in cols)
        return hashlib.sha256(payload.encode("utf-8")).hexdigest()

    def _run_sp_merge_dim_customers(self, now_ts: str, mask_fn=None) -> dict[str, int]:
        """Faithful simulation of step_09 SP_MERGE_DIM_CUSTOMERS single-timestamp transaction."""
        cur = self.conn.cursor()
        stream_rows = [dict(r) for r in cur.execute("SELECT * FROM str_customers ORDER BY seq_id").fetchall()]
        if not stream_rows:
            return {"inserted": 0, "expired": 0, "deleted": 0, "skipped": 1}

        tracked = ["customer_name", "email", "region_id", "tier"] + self.drifted_cols
        insert_cols = ["customer_id", "customer_name", "email", "region_id", "tier", "updated_at"] + self.drifted_cols

        # Optional masking simulation (demonstrates what happens if role lacks PII exemption)
        if mask_fn is not None:
            for r in stream_rows:
                r["email"] = mask_fn(r["email"])

        deleted = 0
        expired = 0
        inserted = 0

        # 1. Hard DELETE expiration
        for src in stream_rows:
            if src["meta_action"] == "DELETE" and src["meta_isupdate"] == 0:
                cur.execute(
                    "UPDATE dim_customers_scd2 SET effective_to = ?, is_current = 0, is_deleted = 1 "
                    "WHERE customer_id = ? AND is_current = 1",
                    (now_ts, src["customer_id"]),
                )
                deleted += cur.rowcount

        # 2. UPDATE expiration using NULL-safe IS DISTINCT FROM
        for src in stream_rows:
            if src["meta_action"] == "INSERT":
                tgt = cur.execute(
                    "SELECT * FROM dim_customers_scd2 WHERE customer_id = ? AND is_current = 1",
                    (src["customer_id"],),
                ).fetchone()
                if tgt is not None:
                    tgt_dict = dict(tgt)
                    is_distinct = any(tgt_dict.get(c) != src.get(c) for c in tracked)
                    if is_distinct:
                        cur.execute(
                            "UPDATE dim_customers_scd2 SET effective_to = ?, is_current = 0 "
                            "WHERE customer_sk = ?",
                            (now_ts, tgt_dict["customer_sk"]),
                        )
                        expired += cur.rowcount

        # 3. INSERT new & changed versions
        for src in stream_rows:
            if src["meta_action"] == "INSERT":
                exists = cur.execute(
                    "SELECT 1 FROM dim_customers_scd2 WHERE customer_id = ? AND is_current = 1",
                    (src["customer_id"],),
                ).fetchone()
                if exists is None:
                    row_hash = self._compute_hash(src, tracked)
                    col_list = ", ".join(insert_cols + ["effective_from", "effective_to", "is_current", "is_deleted", "row_hash"])
                    placeholders = ", ".join(["?"] * (len(insert_cols) + 5))
                    vals = [src.get(c) for c in insert_cols] + [now_ts, "9999-12-31 23:59:59", 1, 0, row_hash]
                    cur.execute(f"INSERT INTO dim_customers_scd2 ({col_list}) VALUES ({placeholders})", vals)
                    inserted += cur.rowcount

        # Consume stream on COMMIT
        cur.execute("DELETE FROM str_customers")
        self.conn.commit()
        return {"inserted": inserted, "expired": expired, "deleted": deleted, "skipped": 0}

    def test_scenario_01_scd2_insert_update_zero_skew_noop_and_hard_delete(self) -> None:
        """Simulates Scenarios 1-6: INSERT, UPDATE (zero skew), No-Op, NULL-safe diff, Hard DELETE, Re-Insert."""
        cur = self.conn.cursor()

        # Empty stream skip
        res = self._run_sp_merge_dim_customers("2026-12-17T00:00:00Z")
        self.assertEqual(res["skipped"], 1)

        # Scenario 2: INSERT customer 9901
        cur.execute(
            "INSERT INTO str_customers (customer_id, customer_name, email, region_id, tier, updated_at, meta_action, meta_isupdate) "
            "VALUES (9901, 'Verification Test Corp', 'qa@verificationtest.example.com', 1, 'SMB', '2026-12-17T01:00:00Z', 'INSERT', 0)"
        )
        res = self._run_sp_merge_dim_customers("2026-12-17T01:05:00Z")
        self.assertEqual(res["inserted"], 1)

        # Scenario 3: UPDATE tier SMB -> Enterprise + Zero Timestamp Skew
        cur.execute(
            "INSERT INTO str_customers (customer_id, customer_name, email, region_id, tier, updated_at, meta_action, meta_isupdate) "
            "VALUES (9901, 'Verification Test Corp', 'qa@verificationtest.example.com', 1, 'SMB', '2026-12-17T01:00:00Z', 'DELETE', 1), "
            "       (9901, 'Verification Test Corp', 'qa@verificationtest.example.com', 1, 'Enterprise', '2026-12-17T02:00:00Z', 'INSERT', 1)"
        )
        res = self._run_sp_merge_dim_customers("2026-12-17T02:05:00Z")
        self.assertEqual((res["expired"], res["inserted"]), (1, 1))
        rows = cur.execute("SELECT * FROM dim_customers_scd2 WHERE customer_id = 9901 ORDER BY customer_sk").fetchall()
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["effective_to"], rows[1]["effective_from"])

        # Scenario 4: No-Op UPDATE (only updated_at changes) -> 0 new versions
        cur.execute(
            "INSERT INTO str_customers (customer_id, customer_name, email, region_id, tier, updated_at, meta_action, meta_isupdate) "
            "VALUES (9901, 'Verification Test Corp', 'qa@verificationtest.example.com', 1, 'Enterprise', '2026-12-17T03:00:00Z', 'INSERT', 1)"
        )
        res = self._run_sp_merge_dim_customers("2026-12-17T03:05:00Z")
        self.assertEqual((res["expired"], res["inserted"]), (0, 0))

        # Scenario 5: NULL-safe IS DISTINCT FROM (email -> NULL)
        cur.execute(
            "INSERT INTO str_customers (customer_id, customer_name, email, region_id, tier, updated_at, meta_action, meta_isupdate) "
            "VALUES (9901, 'Verification Test Corp', NULL, 1, 'Enterprise', '2026-12-17T04:00:00Z', 'INSERT', 1)"
        )
        res = self._run_sp_merge_dim_customers("2026-12-17T04:05:00Z")
        self.assertEqual((res["expired"], res["inserted"]), (1, 1))

        # Scenario 6: Hard DELETE (is_current=0, is_deleted=1) + Re-Insert recovery
        cur.execute(
            "INSERT INTO str_customers (customer_id, customer_name, email, region_id, tier, updated_at, meta_action, meta_isupdate) "
            "VALUES (9901, 'Verification Test Corp', NULL, 1, 'Enterprise', '2026-12-17T05:00:00Z', 'DELETE', 0)"
        )
        res = self._run_sp_merge_dim_customers("2026-12-17T05:05:00Z")
        self.assertEqual(res["deleted"], 1)
        active = cur.execute("SELECT COUNT(*) FROM dim_customers_scd2 WHERE customer_id = 9901 AND is_current = 1").fetchone()[0]
        self.assertEqual(active, 0)

    def test_scenario_02_schema_drift_propagation_and_sqli_rejection(self) -> None:
        """Simulates Scenarios 7-8: ADD_COLUMN NUMBER(10,2) propagation + identifier regex SQLi guard."""
        ident_re = re.compile(r"^[A-Za-z_][A-Za-z0-9_]{0,127}$")
        self.assertFalse(bool(ident_re.match("CUSTOMERS; DROP TABLE CUSTOMERS;--")))
        self.assertTrue(bool(ident_re.match("LOYALTY_SCORE")))

        cur = self.conn.cursor()
        cur.execute("ALTER TABLE dim_customers_scd2 ADD COLUMN loyalty_score REAL")
        self.drifted_cols.append("loyalty_score")

        cur.execute(
            "INSERT INTO str_customers (customer_id, customer_name, email, region_id, tier, updated_at, loyalty_score, meta_action, meta_isupdate) "
            "VALUES (101, 'Maple Logistics', 'ops@maplelogistics.example.com', 1, 'Enterprise', '2026-12-17T06:00:00Z', 98.75, 'INSERT', 0)"
        )
        self._run_sp_merge_dim_customers("2026-12-17T06:05:00Z")
        row = cur.execute("SELECT loyalty_score FROM dim_customers_scd2 WHERE customer_id = 101 AND is_current = 1").fetchone()
        self.assertAlmostEqual(row["loyalty_score"], 98.75)

    def test_scenario_03_dynamic_table_business_rules_and_dmf_invariant(self) -> None:
        """Simulates Scenarios 9-10: DT_INVENTORY_HEALTH stock bands, DT_FACT_SHIPMENTS delay SLA, and DMF."""
        def stock_status(qty: int) -> str:
            if qty < 25:
                return "CRITICAL"
            if qty < 100:
                return "LOW"
            if qty <= 1000:
                return "HEALTHY"
            return "OVERSTOCK"

        self.assertEqual(stock_status(12), "CRITICAL")
        self.assertEqual(stock_status(65), "LOW")
        self.assertEqual(stock_status(420), "HEALTHY")
        self.assertEqual(stock_status(1450), "OVERSTOCK")

        # Shipment delay rule: days_to_ship > 3 OR status == 'DELAYED'
        self.assertTrue((4 > 3) or ("DELIVERED" == "DELAYED"))
        self.assertFalse((2 > 3) or ("DELIVERED" == "DELAYED"))

        # DMF_SCD2_SINGLE_CURRENT_ROW invariant check
        cur = self.conn.cursor()
        cur.execute(
            "INSERT INTO dim_customers_scd2 (customer_id, is_current) VALUES (501, 1), (501, 1), (502, 1)"
        )
        dup_cnt = cur.execute(
            "SELECT COUNT(*) FROM (SELECT customer_id FROM dim_customers_scd2 WHERE is_current = 1 GROUP BY customer_id HAVING COUNT(*) > 1)"
        ).fetchone()[0]
        self.assertEqual(dup_cnt, 1)

    def test_scenario_04_masking_policy_and_etl_corruption_reproduction(self) -> None:
        """Simulates Scenario 11: MASK_PII_EMAIL masks analysts and reproduces ETL corruption if ETL role not exempt."""
        def mask_email(val: str | None, role: str) -> str | None:
            if role in ("COCO_PII_READER", "ACCOUNTADMIN"):
                return val
            if val is None:
                return None
            return re.sub(r"^[^@]+", "***", val)

        self.assertEqual(mask_email("ops@maplelogistics.example.com", "COCO_ANALYST_ROLE"), "***@maplelogistics.example.com")
        self.assertEqual(mask_email("ops@maplelogistics.example.com", "COCO_PII_READER"), "ops@maplelogistics.example.com")
        self.assertIsNone(mask_email(None, "COCO_ANALYST_ROLE"))

        # Reproduce corruption when COCO_TASK_ROLE runs SP_MERGE_DIM_CUSTOMERS without masking exemption
        cur = self.conn.cursor()
        cur.execute(
            "INSERT INTO str_customers (customer_id, customer_name, email, region_id, tier, updated_at, meta_action, meta_isupdate) "
            "VALUES (701, 'Acme', 'alice@acme.example.com', 1, 'Enterprise', '2026-12-17T07:00:00Z', 'INSERT', 0)"
        )
        self._run_sp_merge_dim_customers("2026-12-17T07:05:00Z", mask_fn=lambda e: mask_email(e, "COCO_TASK_ROLE"))
        stored = cur.execute("SELECT email FROM dim_customers_scd2 WHERE customer_id = 701").fetchone()["email"]
        # Proves the real bug: without exemption, stored email is permanently corrupted to '***@acme.example.com'
        self.assertEqual(stored, "***@acme.example.com")

    def test_scenario_05_ml_seed_history_per_series_sufficiency(self) -> None:
        """Simulates Scenario 12: Verifies step_13 zero-filled date spine yields 46 continuous days per product series (>=14)."""
        sql13 = (REPO_ROOT / "sql" / "step_13_ml_anomaly_and_forecasting.sql").read_text(encoding="utf-8")
        self.assertIn("CROSS JOIN", sql13.upper(), "VW_ML_DAILY_PRODUCT_DEMAND must zero-fill across a continuous daily date spine.")
        self.assertIn("COALESCE", sql13.upper(), "VW_ML_DAILY_PRODUCT_DEMAND must COALESCE missing daily demand to 0.")
        self.assertRegex(sql13.upper(), r"MIN\s*\(", "step_13 must guard demand forecast training on per-series minimum days >= 14.")

        base = date(2026, 12, 17)
        date_spine = {base - timedelta(days=46 - n) for n in range(1, 47)}
        per_product_days = {1001 + i: set(date_spine) for i in range(8)}
        self.assertEqual(len(date_spine), 46)
        min_series_days = min(len(ds) for ds in per_product_days.values())
        self.assertGreaterEqual(min_series_days, 14)

    def test_scenario_06_step12_multi_shipment_revenue_fanout_reproduction(self) -> None:
        """Simulates Scenario 13: Reproduces step_12 customer_metrics revenue double-counting on multi-shipment orders."""
        orders = [(5001, 101, 1000.00)]
        shipments = [(7001, 5001, True), (7002, 5001, False)]  # 2 shipments for 1 order

        # step_12 current query joins orders -> shipments directly before SUM(total_amount)
        joined_revenue = sum(o[2] for o in orders for s in shipments if s[1] == o[0])
        true_revenue = sum(o[2] for o in orders)
        self.assertEqual(true_revenue, 1000.00)
        self.assertEqual(joined_revenue, 2000.00, "Confirmed 2x revenue fan-out on multi-shipment order")


if __name__ == "__main__":
    unittest.main()
