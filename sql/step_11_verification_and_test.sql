-- ============================================================================
-- STEP 11: End-to-End Verification & Assertion Suite (Dev / PR Clone CI Only)
-- Excluded from production deploy.yml. Raises hard exceptions on any failure.
-- ============================================================================
USE DATABASE COCO_DB;

-- ----------------------------------------------------------------------------
-- TEST 1: SCD2 INSERT (new customer 9901)
-- ----------------------------------------------------------------------------
MERGE INTO COCO_DB.SOURCE_ERP.CUSTOMERS AS tgt
USING (
  SELECT
    9901 AS customer_id,
    'Verification Test Corp' AS customer_name,
    'qa@verificationtest.example.com' AS email,
    1 AS region_id,
    'SMB' AS tier
) AS src
  ON tgt.customer_id = src.customer_id
WHEN NOT MATCHED THEN
  INSERT (customer_id, customer_name, email, region_id, tier)
  VALUES (src.customer_id, src.customer_name, src.email, src.region_id, src.tier);

CALL COCO_DB.OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS();

EXECUTE IMMEDIATE $$
DECLARE
  v_cnt NUMBER;
  assert_fail EXCEPTION (-20101, 'TEST 1 FAILED: Expected 1 active non-deleted SCD2 row for customer 9901');
BEGIN
  SELECT COUNT(*)
  INTO :v_cnt
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  WHERE customer_id = 9901
    AND is_current = TRUE
    AND is_deleted = FALSE
    AND tier = 'SMB';

  IF (v_cnt <> 1) THEN
    RAISE assert_fail;
  END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- TEST 2: SCD2 UPDATE + Zero Timestamp Skew Verification
-- ----------------------------------------------------------------------------
UPDATE COCO_DB.SOURCE_ERP.CUSTOMERS
SET tier = 'Enterprise',
    updated_at = CURRENT_TIMESTAMP()
WHERE customer_id = 9901;

CALL COCO_DB.OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS();

EXECUTE IMMEDIATE $$
DECLARE
  v_total_cnt   NUMBER;
  v_expired_to  TIMESTAMP_LTZ;
  v_current_frm TIMESTAMP_LTZ;
  assert_cnt    EXCEPTION (-20102, 'TEST 2 FAILED: Expected 2 SCD2 versions (1 expired, 1 current) for customer 9901');
  assert_skew   EXCEPTION (-20103, 'TEST 2 FAILED: Timestamp skew detected between expired effective_to and new effective_from');
BEGIN
  SELECT COUNT(*)
  INTO :v_total_cnt
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  WHERE customer_id = 9901;

  IF (v_total_cnt <> 2) THEN
    RAISE assert_cnt;
  END IF;

  SELECT MAX(effective_to)
  INTO :v_expired_to
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  WHERE customer_id = 9901
    AND is_current = FALSE;

  SELECT MAX(effective_from)
  INTO :v_current_frm
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  WHERE customer_id = 9901
    AND is_current = TRUE
    AND tier = 'Enterprise';

  IF (v_expired_to IS NULL OR v_current_frm IS NULL OR v_expired_to <> v_current_frm) THEN
    RAISE assert_skew;
  END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- TEST 3: SCD2 No-Op Update & Empty-Stream Idempotency
-- ----------------------------------------------------------------------------
UPDATE COCO_DB.SOURCE_ERP.CUSTOMERS
SET tier = tier,
    updated_at = CURRENT_TIMESTAMP()
WHERE customer_id = 9901;

CALL COCO_DB.OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS();
-- Call a second time on empty stream to confirm SKIPPED idempotency
CALL COCO_DB.OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS();

EXECUTE IMMEDIATE $$
DECLARE
  v_total_cnt NUMBER;
  assert_noop EXCEPTION (-20104, 'TEST 3 FAILED: No-op update created a spurious SCD2 version for customer 9901');
BEGIN
  SELECT COUNT(*)
  INTO :v_total_cnt
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  WHERE customer_id = 9901;

  IF (v_total_cnt <> 2) THEN
    RAISE assert_noop;
  END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- TEST 4: SCD2 Hard DELETE Expiration (is_current = FALSE, is_deleted = TRUE)
-- ----------------------------------------------------------------------------
DELETE FROM COCO_DB.SOURCE_ERP.CUSTOMERS
WHERE customer_id = 9901;

CALL COCO_DB.OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS();

EXECUTE IMMEDIATE $$
DECLARE
  v_active_cnt  NUMBER;
  v_deleted_cnt NUMBER;
  assert_del    EXCEPTION (-20105, 'TEST 4 FAILED: Hard DELETE did not expire customer 9901 with is_deleted = TRUE');
BEGIN
  SELECT COUNT(*)
  INTO :v_active_cnt
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  WHERE customer_id = 9901
    AND is_current = TRUE;

  SELECT COUNT(*)
  INTO :v_deleted_cnt
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  WHERE customer_id = 9901
    AND is_current = FALSE
    AND is_deleted = TRUE
    AND effective_to < TO_TIMESTAMP_LTZ('9999-12-31 23:59:59');

  IF (v_active_cnt <> 0 OR v_deleted_cnt <> 1) THEN
    RAISE assert_del;
  END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- TEST 5: Schema Drift with Decimal Precision NUMBER(10,2) + Data Propagation
-- ----------------------------------------------------------------------------
ALTER TABLE COCO_DB.SOURCE_ERP.CUSTOMERS
  ADD COLUMN IF NOT EXISTS loyalty_score NUMBER(10, 2);

CALL COCO_DB.OPENFLOW_CTL.SP_SYNC_SCHEMA_DRIFT('CUSTOMERS', 'DIM_CUSTOMERS_SCD2');

EXECUTE IMMEDIATE $$
DECLARE
  v_precision NUMBER;
  v_scale     NUMBER;
  v_audit_cnt NUMBER;
  v_reg_hash  VARCHAR;
  assert_type EXCEPTION (-20106, 'TEST 5 FAILED: Drifted column LOYALTY_SCORE lost NUMBER(10,2) precision/scale');
  assert_meta EXCEPTION (-20107, 'TEST 5 FAILED: Drift audit log or PIPELINE_TABLE_REGISTRY hash not updated');
BEGIN
  SELECT NUMERIC_PRECISION, NUMERIC_SCALE
  INTO :v_precision, :v_scale
  FROM COCO_DB.INFORMATION_SCHEMA.COLUMNS
  WHERE TABLE_SCHEMA = 'TARGET_MART'
    AND TABLE_NAME = 'DIM_CUSTOMERS_SCD2'
    AND COLUMN_NAME = 'LOYALTY_SCORE';

  IF (v_precision <> 10 OR v_scale <> 2) THEN
    RAISE assert_type;
  END IF;

  SELECT COUNT(*)
  INTO :v_audit_cnt
  FROM COCO_DB.OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG
  WHERE target_table_name = 'DIM_CUSTOMERS_SCD2'
    AND column_name = 'LOYALTY_SCORE'
    AND change_type = 'ADD_COLUMN'
    AND action_taken = 'AUTO_ADDED';

  SELECT ddl_sync_hash
  INTO :v_reg_hash
  FROM COCO_DB.OPENFLOW_CTL.PIPELINE_TABLE_REGISTRY
  WHERE source_table_name = 'CUSTOMERS'
    AND target_table_name = 'DIM_CUSTOMERS_SCD2';

  IF (v_audit_cnt < 1 OR v_reg_hash IS NULL) THEN
    RAISE assert_meta;
  END IF;
END;
$$;

-- Verify dynamic SCD2 data propagation for drifted column LOYALTY_SCORE
UPDATE COCO_DB.SOURCE_ERP.CUSTOMERS
SET loyalty_score = 98.75,
    updated_at = CURRENT_TIMESTAMP()
WHERE customer_id = 101;

CALL COCO_DB.OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS();

EXECUTE IMMEDIATE $$
DECLARE
  v_score NUMBER(10, 2);
  assert_prop EXCEPTION (-20108, 'TEST 5 FAILED: Drifted column value 98.75 was not propagated into DIM_CUSTOMERS_SCD2');
BEGIN
  SELECT loyalty_score
  INTO :v_score
  FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
  WHERE customer_id = 101
    AND is_current = TRUE;

  IF (v_score IS NULL OR v_score <> 98.75) THEN
    RAISE assert_prop;
  END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- TEST 6: Single-Current-Row SCD2 Invariant + SQLi Rejection Test
-- ----------------------------------------------------------------------------
EXECUTE IMMEDIATE $$
DECLARE
  v_dup_current NUMBER;
  v_sqli_blocked BOOLEAN DEFAULT FALSE;
  assert_inv    EXCEPTION (-20109, 'TEST 6 FAILED: Multiple is_current = TRUE rows found for a customer_id');
  assert_sqli   EXCEPTION (-20110, 'TEST 6 FAILED: Malicious identifier was not blocked by SP_SYNC_SCHEMA_DRIFT');
BEGIN
  SELECT COUNT(*)
  INTO :v_dup_current
  FROM (
    SELECT customer_id
    FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2
    WHERE is_current = TRUE
    GROUP BY customer_id
    HAVING COUNT(*) > 1
  );

  IF (v_dup_current > 0) THEN
    RAISE assert_inv;
  END IF;

  BEGIN
    CALL COCO_DB.OPENFLOW_CTL.SP_SYNC_SCHEMA_DRIFT('CUSTOMERS; DROP TABLE CUSTOMERS;--', 'DIM_CUSTOMERS_SCD2');
  EXCEPTION
    WHEN OTHER THEN
      v_sqli_blocked := TRUE;
  END;

  IF (NOT v_sqli_blocked) THEN
    RAISE assert_sqli;
  END IF;
END;
$$;

-- Summary inspection output for CI logs
SELECT
  'ALL_V2_VERIFICATION_TESTS_PASSED' AS verification_status,
  COUNT(*) AS total_scd2_rows,
  COUNT_IF(is_current) AS current_rows,
  COUNT_IF(is_deleted) AS deleted_rows
FROM COCO_DB.TARGET_MART.DIM_CUSTOMERS_SCD2;
