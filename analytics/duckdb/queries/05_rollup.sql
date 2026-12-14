-- =====================================================================
-- 05 — CTE + ROLLUP over the federated join
-- =====================================================================
-- Builds on query 04. The CTE normalises each employee into a
-- (level, band) pair, then GROUP BY ROLLUP returns both the per-band
-- counts within each level AND the per-level subtotals in a single
-- result set. This is the shape of a "pay-band audit" report — how
-- many people in each level are paid below, in, or above the expected
-- band — with totals you can scan down the page.
-- =====================================================================

WITH band_fit AS (
    SELECT
        e.level,
        CASE
            WHEN e.salary < r.min_expected_salary THEN 'below_band'
            WHEN e.salary > r.max_expected_salary THEN 'above_band'
            ELSE 'in_band'
        END AS band
    FROM s3_tables_catalog.__NAMESPACE__.__TABLE__ AS e
    JOIN read_parquet('s3://__WORKSHOP_BUCKET__/duckdb-lab/level_ratings.parquet') AS r
        ON e.level = r.level
)
SELECT
    level,
    band,
    COUNT(*) AS employees
FROM band_fit
GROUP BY ROLLUP (level, band)
ORDER BY level NULLS LAST, band NULLS LAST;
