"""V2 Security, Governance & CI/CD Automated Regression Test Suite.

Audits the COCO Data & AI Platform (V2) codebase for:
  - Group A: All 13 V1 security vulnerability regressions
  - Group B: V2 AI, Cortex LLM/RAG & Streamlit app security risks
  - Group C: GitHub Actions CI/CD supply-chain & secret isolation
  - Group D: Snowflake RBAC least-privilege, PII masking & resource governance

Run with:
  python3 -m unittest -v tests/test_v2_security_and_cicd.py
"""

from __future__ import annotations

import ast
import pathlib
import re
import unittest

import yaml

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SQL_DIR = REPO_ROOT / "sql"
WORKFLOWS_DIR = REPO_ROOT / ".github" / "workflows"
APP_FILE = REPO_ROOT / "app" / "streamlit_control_tower.py"
SEMANTIC_MODEL_FILE = REPO_ROOT / "semantic_models" / "coco_erp_semantic_model.yaml"
GITIGNORE_FILE = REPO_ROOT / ".gitignore"
SQLFLUFF_FILE = REPO_ROOT / ".sqlfluff"


def _read(path: pathlib.Path) -> str:
    return path.read_text(encoding="utf-8")


def _sql_files() -> list[pathlib.Path]:
    return sorted(SQL_DIR.glob("step_*.sql"))


def _strip_sql_comments(sql: str) -> str:
    """Strip -- line comments and /* */ block comments for accurate static checks."""
    no_block = re.sub(r"/\*.*?\*/", "", sql, flags=re.DOTALL)
    return re.sub(r"--[^\n]*", "", no_block)


class TestV1SecurityRegressions(unittest.TestCase):
    """Group A: Regression checks for all 13 V1 security vulnerabilities."""

    def test_v1_01_step08_sqli_defenses(self) -> None:
        sql = _read(SQL_DIR / "step_08_schema_drift_procedure.sql")
        self.assertRegex(
            sql,
            r"REGEXP_LIKE\s*\(\s*:SRC_TABLE\s*,\s*'\^\[A-Za-z_\]\[A-Za-z0-9_\]\{0,127\}\$'\s*\)",
            "SP_SYNC_SCHEMA_DRIFT must validate SRC_TABLE with strict identifier regex",
        )
        self.assertRegex(
            sql,
            r"REGEXP_LIKE\s*\(\s*:TGT_TABLE\s*,\s*'\^\[A-Za-z_\]\[A-Za-z0-9_\]\{0,127\}\$'\s*\)",
            "SP_SYNC_SCHEMA_DRIFT must validate TGT_TABLE with strict identifier regex",
        )
        self.assertRegex(
            sql,
            r"REGEXP_LIKE\s*\(\s*:v_col\s*,\s*'\^\[A-Za-z_\]\[A-Za-z0-9_\]\{0,127\}\$'\s*\)",
            "SP_SYNC_SCHEMA_DRIFT must validate dynamic column identifiers",
        )
        self.assertIn(
            "FROM COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY",
            sql,
            "SP_SYNC_SCHEMA_DRIFT must enforce PIPELINE_TABLE_REGISTRY allowlist",
        )
        self.assertIn(
            "REPLACE(:v_tgt_upper, '\"', '\"\"')",
            sql,
            "SP_SYNC_SCHEMA_DRIFT must double-quote and escape target table identifier",
        )

    def test_v1_02_all_procedures_execute_as_caller(self) -> None:
        proc_pattern = re.compile(
            r"CREATE\s+(?:OR\s+REPLACE\s+)?PROCEDURE\s+([A-Za-z0-9_.$]+)\s*\([^)]*\)(.*?)AS\s*\$\$",
            re.IGNORECASE | re.DOTALL,
        )
        total_procs = 0
        violations: list[str] = []
        for path in _sql_files():
            content = _strip_sql_comments(_read(path))
            for match in proc_pattern.finditer(content):
                total_procs += 1
                proc_name = match.group(1)
                header = match.group(2)
                if re.search(r"EXECUTE\s+AS\s+OWNER", header, re.IGNORECASE):
                    violations.append(f"{path.name}: {proc_name} uses EXECUTE AS OWNER")
                elif not re.search(r"EXECUTE\s+AS\s+CALLER", header, re.IGNORECASE):
                    violations.append(f"{path.name}: {proc_name} omits explicit EXECUTE AS CALLER")
        self.assertGreaterEqual(total_procs, 6, "Expected at least 6 stored procedures in V2")
        self.assertEqual(violations, [], f"Procedure privilege violations: {violations}")

    def test_v1_03_no_accountadmin_outside_step00(self) -> None:
        violations: list[str] = []
        for path in _sql_files():
            if path.name == "step_00_admin_bootstrap.sql":
                continue
            cleaned = _strip_sql_comments(_read(path))
            if re.search(r"\bUSE\s+ROLE\s+ACCOUNTADMIN\b", cleaned, re.IGNORECASE):
                violations.append(path.name)
        self.assertEqual(violations, [], f"USE ROLE ACCOUNTADMIN found outside step_00: {violations}")

    def test_v1_04_no_destructive_create_or_replace_stateful_objects(self) -> None:
        pattern = re.compile(
            r"\bCREATE\s+OR\s+REPLACE\s+(?:DYNAMIC\s+TABLE|EVENT\s+TABLE|TABLE|STREAM)\b",
            re.IGNORECASE,
        )
        violations: list[str] = []
        for path in _sql_files():
            cleaned = _strip_sql_comments(_read(path))
            for m in pattern.finditer(cleaned):
                violations.append(f"{path.name}: {m.group(0)}")
        self.assertEqual(violations, [], f"Destructive CREATE OR REPLACE found: {violations}")

    def test_v1_05_no_snowflake_password(self) -> None:
        targets = [*_sql_files(), WORKFLOWS_DIR / "deploy.yml", APP_FILE]
        violations: list[str] = []
        for path in targets:
            if "SNOWFLAKE_PASSWORD" in _read(path):
                violations.append(str(path.relative_to(REPO_ROOT)))
        self.assertEqual(violations, [], f"Forbidden SNOWFLAKE_PASSWORD found in: {violations}")

        for wf in (WORKFLOWS_DIR / "deploy.yml", WORKFLOWS_DIR / "pr-ci.yml"):
            self.assertIn(
                "SNOWFLAKE_AUTHENTICATOR: SNOWFLAKE_JWT",
                _read(wf),
                f"{wf.name} must use SNOWFLAKE_JWT authentication",
            )

    def test_v1_06_no_root_level_env_secrets_in_workflows(self) -> None:
        for wf_path in sorted(WORKFLOWS_DIR.glob("*.yml")):
            data = yaml.safe_load(_read(wf_path))
            self.assertNotIn("env", data, f"{wf_path.name} must not declare root-level env:")
            for job_name, job_cfg in (data.get("jobs") or {}).items():
                job_env = job_cfg.get("env") or {}
                for k, v in job_env.items():
                    self.assertNotIn(
                        "secrets.",
                        str(v),
                        f"{wf_path.name} job '{job_name}' exposes secret in job-level env '{k}'",
                    )

    def test_v1_07_github_actions_pinned_to_valid_40char_shas(self) -> None:
        sha_pattern = re.compile(r"^[^@]+@([0-9a-f]{40})$")
        placeholder_shas = {"0" * 40, "1" * 40, "a" * 40, "f" * 40}
        found_uses = 0
        violations: list[str] = []

        for wf_path in sorted(WORKFLOWS_DIR.glob("*.yml")):
            data = yaml.safe_load(_read(wf_path))
            for job_name, job_cfg in (data.get("jobs") or {}).items():
                for step in job_cfg.get("steps") or []:
                    uses = step.get("uses")
                    if not uses:
                        continue
                    found_uses += 1
                    m = sha_pattern.match(uses.strip())
                    if not m or m.group(1) in placeholder_shas:
                        violations.append(f"{wf_path.name}:{job_name}: {uses}")

        self.assertGreaterEqual(found_uses, 4, "Expected at least 4 GitHub Action uses: entries")
        self.assertEqual(violations, [], f"Unpinned or placeholder GitHub Action SHAs: {violations}")

    def test_v1_08_no_unquoted_bash_globs_in_deploy(self) -> None:
        deploy_txt = _read(WORKFLOWS_DIR / "deploy.yml")
        self.assertIn("SCRIPTS=(", deploy_txt, "deploy.yml must use an explicit SCRIPTS array")
        self.assertIn('for f in "${SCRIPTS[@]}"; do', deploy_txt)
        self.assertIn('snow sql -f "$f" -x', deploy_txt)
        self.assertNotRegex(deploy_txt, r"\bls\s+sql/", "deploy.yml must not use ls globs")

    def test_v1_09_no_hardcoded_personal_emails(self) -> None:
        personal_email_re = re.compile(
            r"alokdey2k26@gmail\.com|[A-Za-z0-9._%+-]+@(?:gmail|yahoo|hotmail|outlook|icloud)\.com",
            re.IGNORECASE,
        )
        scan_files = [
            *_sql_files(),
            APP_FILE,
            SEMANTIC_MODEL_FILE,
            *sorted(WORKFLOWS_DIR.glob("*.yml")),
        ]
        violations: list[str] = []
        for path in scan_files:
            for lineno, line in enumerate(_read(path).splitlines(), start=1):
                # Ignore the regex pattern line inside pr-ci.yml's own grep check
                if path.name == "pr-ci.yml" and "grep -rnEi" in line:
                    continue
                if personal_email_re.search(line):
                    violations.append(f"{path.relative_to(REPO_ROOT)}:{lineno}: {line.strip()}")
        self.assertEqual(violations, [], f"Hardcoded personal email found: {violations}")

    def test_v1_10_pipeline_table_registry_allowlist_present(self) -> None:
        self.assertIn(
            "CREATE TABLE IF NOT EXISTS COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY",
            _read(SQL_DIR / "step_03_control_plane_tables.sql"),
        )
        self.assertIn(
            "MERGE INTO COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY",
            _read(SQL_DIR / "step_07_target_mart_tables.sql"),
        )
        self.assertIn(
            "FROM COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY",
            _read(SQL_DIR / "step_08_schema_drift_procedure.sql"),
        )

    def test_v1_11_pii_email_columns_tagged_and_masked(self) -> None:
        sql = _read(SQL_DIR / "step_15_governance_and_masking.sql")
        expected_targets = [
            ("TABLE COCO_DB.SOURCE_ERP.CUSTOMERS", "email"),
            ("TABLE COCO_DB.SOURCE_ERP.SUPPLIERS", "contact_email"),
            ("TABLE COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2", "email"),
            ("DYNAMIC TABLE COCO_DB.TARGET_MART.DT_DIM_CUSTOMERS_SCD2", "email"),
        ]
        for obj, col in expected_targets:
            tag_pat = (
                rf"ALTER\s+{re.escape(obj)}\s+MODIFY\s+COLUMN\s+{col}\s+"
                r"SET\s+TAG\s+COCO_DB\.GOVERNANCE\.PII_CLASSIFICATION\s*=\s*'EMAIL'"
            )
            mask_pat = (
                rf"ALTER\s+{re.escape(obj)}\s+MODIFY\s+COLUMN\s+{col}\s+"
                r"SET\s+MASKING\s+POLICY\s+COCO_DB\.GOVERNANCE\.MASK_PII_EMAIL"
            )
            self.assertRegex(sql, tag_pat, f"Missing PII tag on {obj}.{col}")
            self.assertRegex(sql, mask_pat, f"Missing MASK_PII_EMAIL policy on {obj}.{col}")

    def test_v1_12_no_raw_sqlerrm_leakage_in_sql_and_app(self) -> None:
        """Raw SQLERRM must not be persisted into analyst-readable audit tables / external alerts,
        and Streamlit UI must not display raw exception objects directly to users."""
        sql_violations: list[str] = []
        for path in _sql_files():
            for lineno, line in enumerate(_read(path).splitlines(), start=1):
                if re.search(r"\bSQLERRM\b", line):
                    sql_violations.append(f"{path.name}:{lineno}: {line.strip()}")

        app_violations: list[str] = []
        for lineno, line in enumerate(_read(APP_FILE).splitlines(), start=1):
            if re.search(r"st\.(?:warning|error|info)\s*\(.*\{exc\}", line):
                app_violations.append(f"app/streamlit_control_tower.py:{lineno}: {line.strip()}")

        self.assertEqual(
            sql_violations + app_violations,
            [],
            "Raw SQLERRM / exception leakage detected:\n"
            + "\n".join(sql_violations + app_violations),
        )

    def test_v1_13_stray_legacy_file_deleted(self) -> None:
        self.assertFalse(
            (SQL_DIR / "01_phase2_control_plane.sql").exists(),
            "Stray legacy file sql/01_phase2_control_plane.sql must not exist",
        )


class TestV2AIAndAppSecurity(unittest.TestCase):
    """Group B: V2 AI, Cortex LLM/RAG, PII & Streamlit security checks."""

    def test_v2_01_step09_dynamic_sql_hardening(self) -> None:
        sql = _read(SQL_DIR / "step_09_scd2_merge_procedure.sql")
        self.assertRegex(
            sql,
            r"REGEXP_LIKE\s*\(\s*:v_col\s*,\s*'\^\[A-Za-z_\]\[A-Za-z0-9_\]\{0,127\}\$'\s*\)",
            "step_09 must validate INFORMATION_SCHEMA column names via REGEXP_LIKE",
        )
        self.assertIn("REPLACE(:v_col, '\"', '\"\"')", sql)
        self.assertIn("EXECUTE IMMEDIATE :v_expire_sql USING (v_now);", sql)
        self.assertIn("EXECUTE IMMEDIATE :v_insert_sql USING (v_now);", sql)

    def test_v2_02_step12_to_step14_no_unsafe_dynamic_sql(self) -> None:
        for fname in (
            "step_12_cortex_ai_enrichment.sql",
            "step_13_ml_anomaly_and_forecasting.sql",
        ):
            self.assertNotIn(
                "EXECUTE IMMEDIATE",
                _strip_sql_comments(_read(SQL_DIR / fname)).upper(),
                f"{fname} should not use dynamic EXECUTE IMMEDIATE",
            )
        # step_14 uses a static anonymous EXECUTE IMMEDIATE $$ block (no variable concatenation)
        step14 = _strip_sql_comments(_read(SQL_DIR / "step_14_data_quality_dmf_and_observability.sql"))
        self.assertNotRegex(
            step14,
            r"EXECUTE\s+IMMEDIATE\s+:[A-Za-z0-9_]+",
            "step_14 must not execute dynamically concatenated SQL variables",
        )

    def test_v2_03_streamlit_zero_sql_injection_ast(self) -> None:
        """AST-verify that every session.sql() and run_query() call uses static SQL strings
        and Snowpark bind parameters — zero f-strings, .format(), %, or + concatenation."""
        tree = ast.parse(_read(APP_FILE), filename=str(APP_FILE))
        violations: list[str] = []
        checked_calls = 0

        for node in ast.walk(tree):
            if not isinstance(node, ast.Call):
                continue
            func = node.func
            is_run_query = isinstance(func, ast.Name) and func.id == "run_query"
            is_session_sql = isinstance(func, ast.Attribute) and func.attr == "sql"
            if not (is_run_query or is_session_sql):
                continue

            # Ignore the run_query wrapper's internal pass-through `session.sql(sql, ...)`
            if is_session_sql and node.args and isinstance(node.args[0], ast.Name) and node.args[0].id == "sql":
                continue

            checked_calls += 1
            sql_arg = node.args[1] if is_run_query and len(node.args) >= 2 else (node.args[0] if node.args else None)
            if sql_arg is None:
                continue

            if isinstance(sql_arg, ast.JoinedStr):
                violations.append(f"Line {node.lineno}: f-string used in SQL query")
            elif isinstance(sql_arg, ast.Call) and isinstance(sql_arg.func, ast.Attribute) and sql_arg.func.attr == "format":
                violations.append(f"Line {node.lineno}: .format() used in SQL query")
            elif isinstance(sql_arg, ast.BinOp) and isinstance(sql_arg.op, (ast.Mod, ast.Add)):
                violations.append(f"Line {node.lineno}: binary string interpolation used in SQL query")

        self.assertGreaterEqual(checked_calls, 10, "Expected >=10 SQL calls in streamlit_control_tower.py")
        self.assertEqual(violations, [], f"SQL injection patterns in Streamlit app: {violations}")

    def test_v2_04_step12_prompt_injection_defenses(self) -> None:
        """Verify step_12 prompt framing AND sanitization of newlines/delimiters/embeddings."""
        sql = _read(SQL_DIR / "step_12_cortex_ai_enrichment.sql")
        self.assertIn("'role', 'system'", sql)
        self.assertIn("<erp_record>", sql)

        # Check 1: Untrusted text fields should strip control chars/newlines/semicolons
        # (not just '<' and '>') and bound length before LLM/CLASSIFY_TEXT prompts.
        has_newline_strip = bool(re.search(r"REGEXP_REPLACE\s*\([^)]*\\r|\\n|CHR\(10\)|CHR\(13\)", sql))
        self.assertTrue(
            has_newline_strip,
            "step_12 profile_payload/order_payload only strips '<' and '>'; must also strip "
            "newlines/control characters/delimiters and truncate untrusted ERP strings",
        )

        # Check 2: AI_CATALOG_EMBEDDINGS.search_text should be sanitized before indexing in RAG
        embed_section = sql.split("3.3 Generate 768-dim Catalog Embeddings")[1]
        self.assertIn(
            "REPLACE(",
            embed_section,
            "step_12 AI_CATALOG_EMBEDDINGS.search_text does not sanitize untrusted ERP text "
            "before indexing into COCO_CATALOG_SEARCH_SVC (indirect prompt injection vector)",
        )

    def test_v2_05_streamlit_rag_prompt_injection_defenses(self) -> None:
        """Verify Tab 5 RAG prompt enforces input length cap, Cortex guardrails, and safe output rendering."""
        app_src = _read(APP_FILE)
        self.assertIn("<retrieved_context>", app_src)
        self.assertIn("<user_question>", app_src)

        issues: list[str] = []
        if "max_chars=" not in app_src:
            issues.append("st.text_input for user_question lacks max_chars length cap (token/context flooding risk)")
        if "'guardrails'" not in app_src and '"guardrails"' not in app_src:
            issues.append("CORTEX.COMPLETE options omit 'guardrails': TRUE")
        if re.search(r"st\.write\s*\(\s*answer_text\s*\)", app_src):
            issues.append(
                "st.write(answer_text) renders raw LLM Markdown without escaping links/images "
                "(indirect prompt injection phishing/exfiltration risk; use st.text() or escape Markdown)"
            )
        self.assertEqual(issues, [], "Streamlit RAG prompt-injection hardening gaps:\n- " + "\n- ".join(issues))

    def test_v2_06_no_pii_email_in_semantic_model(self) -> None:
        model = yaml.safe_load(_read(SEMANTIC_MODEL_FILE))
        violations: list[str] = []
        email_re = re.compile(r"\b(?:contact_)?email\b", re.IGNORECASE)

        for tbl in model.get("tables") or []:
            tname = tbl.get("name", "unknown")
            for section in ("dimensions", "time_dimensions", "measures", "filters"):
                for item in tbl.get(section) or []:
                    for field in ("name", "expr"):
                        if email_re.search(str(item.get(field, ""))):
                            violations.append(f"table.{tname}.{section}.{item.get('name')} ({field})")

        for vq in model.get("verified_queries") or []:
            if email_re.search(str(vq.get("sql", ""))):
                violations.append(f"verified_queries.{vq.get('name')}")

        self.assertEqual(violations, [], f"PII email column exposed in semantic model: {violations}")

    def test_v2_07_no_pii_email_in_ai_tables_llm_or_search(self) -> None:
        sql = _strip_sql_comments(_read(SQL_DIR / "step_12_cortex_ai_enrichment.sql"))
        email_hits = re.findall(r"\b(?:c\.|s\.)?(?:contact_)?email\b", sql, re.IGNORECASE)
        self.assertEqual(
            email_hits,
            [],
            f"PII email column referenced in step_12 Cortex AI/embeddings/search: {email_hits}",
        )


class TestV2CICDAndWorkflowSecurity(unittest.TestCase):
    """Group C: GitHub Actions workflow & CI/CD security checks."""

    def test_v2_08_pr_ci_blocks_fork_prs_from_secrets(self) -> None:
        pr_ci = yaml.safe_load(_read(WORKFLOWS_DIR / "pr-ci.yml"))
        # PyYAML parses bare `on:` as boolean True
        triggers = pr_ci.get(True) or pr_ci.get("on") or {}
        self.assertIn("pull_request", triggers)
        self.assertNotIn(
            "pull_request_target",
            triggers,
            "pr-ci.yml must never use pull_request_target (pwn-request risk)",
        )
        clone_job = pr_ci["jobs"]["pr-clone-test"]
        self.assertEqual(
            clone_job.get("if"),
            "github.event.pull_request.head.repo.full_name == github.repository",
            "pr-clone-test must explicitly block fork PRs",
        )

    def test_v2_09_pr_ci_isolates_prod_secrets_with_dedicated_environment(self) -> None:
        """pr-clone-test must use a dedicated environment & non-prod PR role/secrets,
        never reusing production SNOWFLAKE_PRIVATE_KEY_RAW / SNOWFLAKE_ROLE on unreviewed PRs."""
        pr_ci = yaml.safe_load(_read(WORKFLOWS_DIR / "pr-ci.yml"))
        clone_job = pr_ci["jobs"]["pr-clone-test"]
        has_isolated_env = bool(clone_job.get("environment"))
        pr_ci_txt = _read(WORKFLOWS_DIR / "pr-ci.yml")
        reuses_prod_secret_names = "secrets.SNOWFLAKE_PRIVATE_KEY_RAW" in pr_ci_txt

        self.assertTrue(
            has_isolated_env and not reuses_prod_secret_names,
            "pr-clone-test lacks a dedicated GitHub environment and reuses production secret "
            "names (SNOWFLAKE_PRIVATE_KEY_RAW / SNOWFLAKE_ROLE), allowing unreviewed same-repo "
            "branch PRs to execute arbitrary SQL under the production owner role.",
        )

    def test_v2_10_pr_ci_static_scan_covers_event_tables_and_execute_as_owner(self) -> None:
        pr_ci_txt = _read(WORKFLOWS_DIR / "pr-ci.yml")
        missing: list[str] = []
        if "EVENT" not in pr_ci_txt:
            missing.append("CREATE OR REPLACE EVENT TABLE / DYNAMIC TABLE check")
        if "EXECUTE" not in pr_ci_txt or "OWNER" not in pr_ci_txt:
            missing.append("EXECUTE AS OWNER / missing EXECUTE AS CALLER check")
        self.assertEqual(missing, [], f"pr-ci.yml static scan missing checks: {missing}")

    def test_v2_11_deploy_workflow_excludes_bootstrap_seed_and_tests(self) -> None:
        deploy_txt = _read(WORKFLOWS_DIR / "deploy.yml")
        deploy = yaml.safe_load(deploy_txt)
        self.assertEqual(deploy.get("permissions"), {"contents": "read"})
        self.assertEqual(deploy["jobs"]["deploy"].get("environment"), "production")
        for excluded in (
            "step_00_admin_bootstrap.sql",
            "step_05_source_seed_data.sql",
            "step_11_verification_and_test.sql",
        ):
            self.assertNotIn(
                f'"{excluded}"',
                deploy_txt,
                f"deploy.yml must not execute {excluded} in production",
            )
            self.assertNotIn(
                f'"sql/{excluded}"',
                deploy_txt,
                f"deploy.yml must not execute sql/{excluded} in production",
            )

    def test_v2_12_gitignore_and_sqlfluff_hygiene(self) -> None:
        gitignore = _read(GITIGNORE_FILE)
        for entry in (".env", "*.pem", "*.p8", "*.key", "secrets/"):
            self.assertIn(entry, gitignore, f".gitignore missing secret pattern: {entry}")
        sqlfluff = _read(SQLFLUFF_FILE)
        self.assertIn("dialect = snowflake", sqlfluff)


class TestV2RBACAndGovernance(unittest.TestCase):
    """Group D: RBAC least-privilege, append-only audits, masking & cost governance."""

    def test_v2_13_append_only_audit_tables_enforced(self) -> None:
        step15 = _strip_sql_comments(_read(SQL_DIR / "step_15_governance_and_masking.sql"))
        for tbl in ("SCHEMA_DRIFT_AUDIT_LOG", "PIPELINE_RUN_AUDIT"):
            self.assertRegex(
                step15,
                rf"REVOKE\s+UPDATE,\s*DELETE,\s*TRUNCATE\s+ON\s+TABLE\s+COCO_DB\.OPENFLOW_CTL\.{tbl}\s+FROM\s+ROLE\s+COCO_TASK_ROLE",
            )
            self.assertRegex(
                step15,
                rf"GRANT\s+SELECT,\s*INSERT\s+ON\s+TABLE\s+COCO_DB\.OPENFLOW_CTL\.{tbl}\s+TO\s+ROLE\s+COCO_TASK_ROLE",
            )

        # DQ_OBSERVABILITY_LOG in AI_OPS is also an audit/observability log and must not
        # inherit UPDATE from blanket `GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA AI_OPS`
        dq_revoked = bool(
            re.search(
                r"REVOKE\s+UPDATE.*ON\s+TABLE\s+COCO_DB\.AI_OPS\.DQ_OBSERVABILITY_LOG",
                step15,
                re.IGNORECASE,
            )
        )
        self.assertTrue(
            dq_revoked,
            "step_15 grants UPDATE on ALL TABLES IN SCHEMA AI_OPS to COCO_TASK_ROLE and "
            "COCO_AI_ROLE without revoking UPDATE on append-only AI_OPS.DQ_OBSERVABILITY_LOG",
        )

    def test_v2_14_least_privilege_rbac_no_overgrants(self) -> None:
        step15 = _strip_sql_comments(_read(SQL_DIR / "step_15_governance_and_masking.sql"))
        issues: list[str] = []
        if re.search(
            r"GRANT\s+[^;]*\bINSERT\b[^;]*ON\s+TABLE\s+COCO_DB\.OPENFLOW_CTL\.PIPELINE_TABLE_REGISTRY\s+TO\s+ROLE\s+COCO_TASK_ROLE",
            step15,
            re.IGNORECASE,
        ):
            issues.append(
                "COCO_TASK_ROLE has INSERT on PIPELINE_TABLE_REGISTRY (weakens SQLi allowlist defense-in-depth)"
            )
        if re.search(
            r"GRANT\s+[^;]*\bALTER\b[^;]*ON\s+ALL\s+TABLES\s+IN\s+SCHEMA\s+COCO_DB\.SOURCE_ERP\s+TO\s+ROLE\s+COCO_TASK_ROLE",
            step15,
            re.IGNORECASE,
        ):
            issues.append(
                "COCO_TASK_ROLE has unnecessary ALTER on SOURCE_ERP tables (tasks only ALTER TARGET_MART)"
            )
        self.assertEqual(issues, [], "RBAC over-privilege detected:\n- " + "\n- ".join(issues))

    def test_v2_15_required_ml_dmf_and_alert_privileges_granted(self) -> None:
        step00 = _strip_sql_comments(_read(SQL_DIR / "step_00_admin_bootstrap.sql"))
        step15 = _strip_sql_comments(_read(SQL_DIR / "step_15_governance_and_masking.sql"))
        missing: list[str] = []

        if not re.search(
            r"GRANT\s+EXECUTE\s+ALERT\s+ON\s+ACCOUNT\s+TO\s+ROLE\s+COCO_DEPLOY_ROLE",
            step00,
            re.IGNORECASE,
        ):
            missing.append("step_00: GRANT EXECUTE ALERT ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE (owner of step_14 alerts)")
        if not re.search(
            r"GRANT\s+EXECUTE\s+DATA\s+METRIC\s+FUNCTION\s+ON\s+ACCOUNT\s+TO\s+ROLE\s+COCO_DEPLOY_ROLE",
            step00,
            re.IGNORECASE,
        ):
            missing.append("step_00: GRANT EXECUTE DATA METRIC FUNCTION ON ACCOUNT TO ROLE COCO_DEPLOY_ROLE")
        if not re.search(
            r"GRANT\s+CREATE\s+SNOWFLAKE\.ML\.ANOMALY_DETECTION\s+ON\s+SCHEMA\s+COCO_DB\.AI_OPS\s+TO\s+ROLE\s+COCO_TASK_ROLE",
            step15,
            re.IGNORECASE,
        ):
            missing.append("step_15: GRANT CREATE SNOWFLAKE.ML.ANOMALY_DETECTION ON SCHEMA AI_OPS TO ROLE COCO_TASK_ROLE")
        if not re.search(
            r"GRANT\s+CREATE\s+SNOWFLAKE\.ML\.FORECAST\s+ON\s+SCHEMA\s+COCO_DB\.AI_OPS\s+TO\s+ROLE\s+COCO_TASK_ROLE",
            step15,
            re.IGNORECASE,
        ):
            missing.append("step_15: GRANT CREATE SNOWFLAKE.ML.FORECAST ON SCHEMA AI_OPS TO ROLE COCO_TASK_ROLE")
        if not re.search(
            r"GRANT\s+USAGE\s+ON\s+(?:ALL\s+FUNCTIONS|FUNCTION\s+COCO_DB\.AI_OPS\.DMF_SCD2_SINGLE_CURRENT_ROW)",
            step15,
            re.IGNORECASE,
        ):
            missing.append("step_15: GRANT USAGE ON FUNCTION AI_OPS.DMF_SCD2_SINGLE_CURRENT_ROW TO ROLE COCO_TASK_ROLE")

        self.assertEqual(missing, [], "Missing RBAC privileges required for V2 execution:\n- " + "\n- ".join(missing))

    def test_v2_16_masking_policy_compatibility_with_etl_and_dynamic_tables(self) -> None:
        """If MASK_PII_EMAIL is attached to SOURCE_ERP.CUSTOMERS.email and DIM_CUSTOMERS_SCD2.email,
        COCO_TASK_ROLE (SCD2 merge) and COCO_DEPLOY_ROLE (DT owner) must be able to propagate
        unmasked values internally or masking will permanently overwrite SCD2 emails with '***@...'."""
        step00 = _strip_sql_comments(_read(SQL_DIR / "step_00_admin_bootstrap.sql"))
        step15 = _strip_sql_comments(_read(SQL_DIR / "step_15_governance_and_masking.sql"))
        policy_match = re.search(
            r"CREATE\s+OR\s+ALTER\s+MASKING\s+POLICY\s+COCO_DB\.GOVERNANCE\.MASK_PII_EMAIL(.*?);",
            step15,
            re.IGNORECASE | re.DOTALL,
        )
        self.assertIsNotNone(policy_match, "MASK_PII_EMAIL policy not found")
        policy_body = policy_match.group(1)

        task_exempt = (
            "COCO_TASK_ROLE" in policy_body
            or "GRANT ROLE COCO_PII_READER TO ROLE COCO_TASK_ROLE" in step00
        )
        deploy_exempt = (
            "COCO_DEPLOY_ROLE" in policy_body
            or "GRANT ROLE COCO_PII_READER TO ROLE COCO_DEPLOY_ROLE" in step00
        )
        self.assertTrue(
            task_exempt and deploy_exempt,
            "MASK_PII_EMAIL masks email for COCO_TASK_ROLE and COCO_DEPLOY_ROLE; "
            "SP_MERGE_DIM_CUSTOMERS (EXECUTE AS CALLER) and DT_DIM_CUSTOMERS_SCD2 refresh "
            "will materialize '***@domain' into TARGET_MART, permanently corrupting cleartext "
            "PII and SCD2 ROW_HASH even for COCO_PII_READER.",
        )

    def test_v2_17_resource_monitored_warehouse_used_consistently(self) -> None:
        """All Dynamic Tables, Cortex Search Services, and Alerts must use the resource-monitored
        COCO_ETL_WH created in step_00 rather than unmonitored/ungranted COMPUTE_WH."""
        violations: list[str] = []
        for path in _sql_files():
            for lineno, line in enumerate(_read(path).splitlines(), start=1):
                if re.search(r"\bWAREHOUSE\s*=\s*COMPUTE_WH\b", line, re.IGNORECASE):
                    violations.append(f"{path.name}:{lineno}: {line.strip()}")
        self.assertEqual(
            violations,
            [],
            "Hardcoded unmonitored/ungranted COMPUTE_WH detected (use COCO_ETL_WH):\n"
            + "\n".join(violations),
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
