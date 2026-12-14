-- =====================================================================
-- 02 — Vectorised aggregation over Iceberg
-- =====================================================================
-- A classic GROUP BY with four aggregate functions. On a Parquet-backed
-- Iceberg table DuckDB pushes the projection down to the file reader and
-- streams columns through its vectorised executor, so this runs in a
-- few hundred milliseconds even on a 2 vCPU pod.
-- =====================================================================

SELECT
    level,
    COUNT(*)           AS employee_count,
    AVG(salary)        AS avg_salary,
    MIN(salary)        AS min_salary,
    MAX(salary)        AS max_salary,
    STDDEV_POP(salary) AS stddev_salary
FROM s3_tables_catalog.__NAMESPACE__.__TABLE__
GROUP BY level
ORDER BY level;
