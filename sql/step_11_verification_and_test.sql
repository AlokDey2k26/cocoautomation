-- ============================================================================
-- STEP 11: End-to-End Verification & Test Script (SCD-2 + Schema Drift)
-- ============================================================================
USE DATABASE COCO_DB;

-- 1. Trigger an SCD Type 2 change
UPDATE SOURCE_ERP.CUSTOMERS
SET tier = 'Strategic', updated_at = CURRENT_TIMESTAMP()
WHERE customer_id = 101;

-- Manually execute merge procedure (or wait for 5-min task)
CALL OPENFLOW_CTL.SP_MERGE_DIM_CUSTOMERS();

-- Verify SCD-2 history (should show 1 expired row + 1 current row for customer 101)
SELECT * FROM TARGET_MART.DIM_CUSTOMERS_SCD2 ORDER BY customer_id, effective_from;

-- 2. Trigger Schema Drift (add a new column to source)
ALTER TABLE SOURCE_ERP.CUSTOMERS ADD COLUMN loyalty_score NUMBER;

-- Run drift sync procedure
CALL OPENFLOW_CTL.SP_SYNC_SCHEMA_DRIFT('CUSTOMERS', 'DIM_CUSTOMERS_SCD2');

-- Verify drift audit log & run audit
SELECT * FROM OPENFLOW_CTL.SCHEMA_DRIFT_AUDIT_LOG ORDER BY event_ts DESC;
SELECT * FROM OPENFLOW_CTL.PIPELINE_RUN_AUDIT ORDER BY start_ts DESC;
