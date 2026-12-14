-- =====================================================================
-- 01 — Catalog smoke test
-- =====================================================================
-- Proves two things at once:
--   1. The S3 Tables catalog attach from init.sql resolved (listing the
--      catalog contents only works once the REST client has authenticated
--      via the IRSA chain)
--   2. The target Iceberg table is reachable and has rows
-- =====================================================================

SHOW ALL TABLES;

SELECT COUNT(*) AS rows
FROM s3_tables_catalog.__NAMESPACE__.__TABLE__;
