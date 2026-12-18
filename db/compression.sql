-- ============================================================================
-- db/compression.sql
--
-- Columnstore (compression) for the raw home-observe hypertables:
-- plenticore and idm are moved to the columnstore once their data is older
-- than 90 days.
--
-- Separate from db/init.sql (schema) and db/long-range.sql (continuous
-- aggregates + refresh policies). Compression is deliberately not part of
-- either: it is a storage/lifecycle concern and can be rolled back
-- independently.
--
-- Why 90 days
-- -----------
--   * Dashboard queries read raw data only for ranges < 2 days (see
--     LONG_RANGE_PLAN.md section 2.1); longer ranges hit the CAGGs.
--   * CAGG refresh policies only re-scan 3 hours (5m), 2 days (1h) and
--     7 days (1d) of raw data, so scheduled refreshes never touch chunks that
--     are eligible for compression. A one-time full-history CAGG backfill
--     still works, just reads compressed chunks (slower).
--   * 90 days keeps plenty of recent raw data in the rowstore for ad-hoc
--     queries and debugging.
--
-- Requirements
-- ------------
--   * TimescaleDB >= 2.18 (columnstore API: timescaledb.enable_columnstore,
--     add_columnstore_policy/remove_columnstore_policy). Verified below.
--     The legacy compression API (timescaledb.compress,
--     add_compression_policy) is deprecated since 2.18 and not used here.
--   * plenticore and idm must exist as hypertables (created by db/init.sql or
--     by the observers on first run).
--   * A privileged role (owner of the hypertables / appropriate role).
--
-- How to apply
-- ------------
--   psql -h HOST -U ROLE -d DBNAME -f db/compression.sql
--
--   Statement-by-statement (psql default auto-commit) is fine; no statement
--   here requires or forbids a transaction block. Idempotent: re-running
--   keeps the existing settings and policies, and corrects a policy whose
--   `after` is not 90 days.
--
-- Settings
-- --------
--   * orderby = 'time DESC' (default; set explicitly).
--   * segmentby = '' : single-device tables, there is no device/tag column to
--     segment by. An empty string disables TimescaleDB's automatic segmentby
--     selection (which would otherwise pick a column from pg_stats with no
--     meaningful cardinality for these tables).
--   * Bloom/sparse indexes: TimescaleDB defaults are kept.
--
-- Notes
-- -----
--   * Compression is per chunk and applies to new chunks only; existing
--     columnstore chunks keep their settings. No data is rewritten here.
--   * The observers keep inserting normally: chunks younger than 90 days stay
--     in the rowstore, so inserts are unaffected.
--   * Continuous aggregates are intentionally left uncompressed (they are
--     small and queried directly). Add separate policies later if needed.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 0) Pre-flight checks: TimescaleDB >= 2.18, tables exist as hypertables.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_version text;
  v_missing text[];
  r record;
BEGIN
  SELECT extversion INTO v_version
  FROM pg_extension
  WHERE extname = 'timescaledb';

  IF v_version IS NULL THEN
    RAISE EXCEPTION 'timescaledb extension is not installed in this database';
  END IF;

  IF (split_part(v_version, '.', 1)::int, split_part(v_version, '.', 2)::int) < (2, 18) THEN
    RAISE EXCEPTION
      'timescaledb % found, but >= 2.18 is required for the columnstore API',
      v_version;
  END IF;
  RAISE NOTICE 'timescaledb % detected (>= 2.18 required)', v_version;

  SELECT array_agg(t) INTO v_missing
  FROM unnest(ARRAY['plenticore', 'idm']) AS t
  WHERE NOT EXISTS (
    SELECT 1
    FROM timescaledb_information.hypertables h
    WHERE h.hypertable_schema = current_schema()
      AND h.hypertable_name = t
  );

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'not a hypertable in schema %: %',
      current_schema(), array_to_string(v_missing, ', ');
  END IF;

  FOR r IN
    SELECT h.hypertable_name
    FROM timescaledb_information.hypertables h
    WHERE h.hypertable_schema = current_schema()
      AND h.hypertable_name IN ('plenticore', 'idm')
  LOOP
    RAISE NOTICE 'hypertable %.% found', current_schema(), r.hypertable_name;
  END LOOP;
END $$;


-- ----------------------------------------------------------------------------
-- 1) Enable the columnstore (idempotent: settings are simply re-applied).
-- ----------------------------------------------------------------------------
ALTER TABLE plenticore SET (
  timescaledb.enable_columnstore,
  timescaledb.orderby = 'time DESC',
  timescaledb.segmentby = ''
);

ALTER TABLE idm SET (
  timescaledb.enable_columnstore,
  timescaledb.orderby = 'time DESC',
  timescaledb.segmentby = ''
);


-- ----------------------------------------------------------------------------
-- 2) Columnstore policies: move chunks older than 90 days to the columnstore.
--
--    Idempotent: an existing policy with after = 90 days is left untouched;
--    a policy with a different age (e.g. auto-created with the chunk interval)
--    is replaced so the 90-day rule is enforced.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  r       record;
  v_rel   regclass;
  v_job   integer;
  v_after text;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES ('plenticore'), ('idm')) AS t(table_name)
  LOOP
    v_rel := format('%I.%I', current_schema(), r.table_name)::regclass;

    SELECT j.job_id, j.config->>'compress_after'
      INTO v_job, v_after
      FROM timescaledb_information.jobs j
     WHERE j.proc_name = 'policy_compression'
       AND j.hypertable_schema = current_schema()
       AND j.hypertable_name = r.table_name;

    IF v_job IS NOT NULL THEN
      IF v_after IS NOT NULL AND v_after::interval = INTERVAL '90 days' THEN
        RAISE NOTICE 'columnstore policy for % already exists with after=%; skipping',
          r.table_name, v_after;
        CONTINUE;
      END IF;

      RAISE NOTICE 'columnstore policy for % exists with after=%; replacing with 90 days',
        r.table_name, coalesce(v_after, '<created_before/none>');
      CALL remove_columnstore_policy(hypertable => v_rel, if_exists => true);
    END IF;

    CALL add_columnstore_policy(
      hypertable    => v_rel,
      after         => INTERVAL '90 days',
      if_not_exists => true
    );
    RAISE NOTICE 'created columnstore policy for % (after 90 days)', r.table_name;
  END LOOP;
END $$;


-- ----------------------------------------------------------------------------
-- 3) Verification queries (commented; manual)
-- ----------------------------------------------------------------------------
-- -- settings: expect enable_columnstore, orderby time DESC, empty segmentby
-- SELECT * FROM timescaledb_information.hypertable_columnstore_settings;
--
-- -- policies: expect one per hypertable, config with compress_after = 90 days
-- SELECT job_id, application_name, schedule_interval, hypertable_name, config
-- FROM timescaledb_information.jobs
-- WHERE proc_name = 'policy_compression'
-- ORDER BY job_id;
--
-- -- per-chunk state: chunks older than 90 days become "Compressed" after the
-- -- next policy run
-- SELECT chunk_name, compression_status
-- FROM timescaledb_information.chunks
-- WHERE hypertable_name IN ('plenticore', 'idm')
-- ORDER BY hypertable_name, range_start;
--
-- -- storage savings per hypertable
-- SELECT * FROM hypertable_columnstore_stats('plenticore');
-- SELECT * FROM hypertable_columnstore_stats('idm');


-- ----------------------------------------------------------------------------
-- 4) Rollback / down migration (commented; manual)
--
--    Removing the policy stops future compression. Disabling the columnstore
--    keeps already-compressed chunks as they are; to convert them back, run
--    convert_to_rowstore per chunk (list them with the query above), e.g.:
--      CALL convert_to_rowstore('_timescaledb_internal._hyper_1_1_chunk');
-- ----------------------------------------------------------------------------
-- SELECT remove_columnstore_policy('plenticore');
-- SELECT remove_columnstore_policy('idm');
--
-- ALTER TABLE plenticore SET (timescaledb.enable_columnstore = false);
-- ALTER TABLE idm SET (timescaledb.enable_columnstore = false);
