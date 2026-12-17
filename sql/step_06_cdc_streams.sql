-- ============================================================================
-- STEP 06: CDC Streams on Key Source ERP Tables
-- ============================================================================
USE DATABASE COCO_DB;
USE SCHEMA SOURCE_ERP;

CREATE OR REPLACE STREAM STR_CUSTOMERS ON TABLE CUSTOMERS;
CREATE OR REPLACE STREAM STR_PRODUCTS ON TABLE PRODUCTS;
CREATE OR REPLACE STREAM STR_ORDERS ON TABLE ORDERS;
