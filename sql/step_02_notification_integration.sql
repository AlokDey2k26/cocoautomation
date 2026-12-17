-- ============================================================================
-- STEP 02: Native Email Notification Integration
-- Note: Requires ACCOUNTADMIN role
-- ============================================================================
USE ROLE ACCOUNTADMIN;

CREATE OR REPLACE NOTIFICATION INTEGRATION COCO_EMAIL_INT
  TYPE = 'EMAIL'
  ENABLED = TRUE
  ALLOWED_RECIPIENTS = ('alokdey2k26@gmail.com');
