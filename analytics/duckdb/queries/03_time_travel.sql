-- =====================================================================
-- 03 — Iceberg metadata tables and time travel
-- =====================================================================
-- DuckDB's iceberg extension exposes snapshot history and per-manifest
-- metadata as table functions (iceberg_snapshots, iceberg_metadata),
-- and a time-travel read via iceberg_scan(..., snapshot_from_id => ...).
-- This file walks the three in order: commit history, manifest-level
-- details, then a row-count of the table as it looked at the first
-- snapshot — a one-line demonstration of Iceberg time travel that
-- stays portable across different seedings of the table.
-- =====================================================================

-- Commit history: one row per snapshot, oldest first
SELECT *
FROM iceberg_snapshots('s3_tables_catalog.__NAMESPACE__.__TABLE__')
ORDER BY timestamp_ms;

-- Per-manifest metadata: data files, record counts, file formats
SELECT *
FROM iceberg_metadata('s3_tables_catalog.__NAMESPACE__.__TABLE__');

-- Time travel: read the table as it looked at the first snapshot.
-- iceberg_scan is a table function and does not accept a subquery
-- for snapshot_from_id, so capture the first snapshot_id into a
-- session variable and reference it via getvariable().
SET VARIABLE first_snap = (
    SELECT snapshot_id
    FROM iceberg_snapshots('s3_tables_catalog.__NAMESPACE__.__TABLE__')
    ORDER BY timestamp_ms
    LIMIT 1
);

SELECT COUNT(*) AS rows_at_first_snapshot
FROM iceberg_scan(
    's3_tables_catalog.__NAMESPACE__.__TABLE__',
    snapshot_from_id => getvariable('first_snap')
);
