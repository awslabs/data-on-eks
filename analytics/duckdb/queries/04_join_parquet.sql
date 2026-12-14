-- =====================================================================
-- 04 — Federated join: Iceberg table ⟗ Parquet lookup on raw S3
-- =====================================================================
-- Joins the Iceberg employee table (S3 Tables REST catalog) with the
-- small level_ratings Parquet seeded by deploy-duckdb.sh into the
-- workshop bucket. Both reads go through the same `httpfs` + `aws`
-- extensions and the same credential_chain — a single query plan
-- spans two storage layers with no explicit mount or import step.
-- =====================================================================

SELECT
    e.id,
    e.name,
    e.level,
    r.tier_name,
    e.salary,
    r.min_expected_salary,
    r.max_expected_salary,
    CASE
        WHEN e.salary < r.min_expected_salary THEN 'below_band'
        WHEN e.salary > r.max_expected_salary THEN 'above_band'
        ELSE 'in_band'
    END AS band_fit
FROM s3_tables_catalog.__NAMESPACE__.__TABLE__ AS e
JOIN read_parquet('s3://__WORKSHOP_BUCKET__/duckdb-lab/level_ratings.parquet') AS r
    ON e.level = r.level
ORDER BY e.level, e.salary DESC;
