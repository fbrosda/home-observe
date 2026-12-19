-- ============================================================================
-- db/long-range.sql
--
-- Long-range visualization support for the home-observe TimescaleDB:
-- six materialized-only continuous aggregates (CAGGs) + refresh policies
-- + optional Grafana grants. See LONG_RANGE_PLAN.md sections 1.1-1.4.
--
-- Summary
-- -------
--   CAGG            source      bucket     start_offset  end_offset   schedule
--   plenticore_5m   plenticore  5 minutes  3 hours       5 minutes    10 minutes
--   plenticore_1h   plenticore  1 hour     2 days        10 minutes   30 minutes
--   plenticore_1d   plenticore  1 day      7 days        1 hour       6 hours
--   idm_5m          idm         5 minutes  3 hours       5 minutes    10 minutes
--   idm_1h          idm         1 hour     2 days        10 minutes   30 minutes
--   idm_1d          idm         1 day      7 days        1 hour       6 hours
--
-- Requirements
-- ------------
--   * TimescaleDB >= 2.7 (checked below): needed for FILTER in aggregate
--     expressions and ordered-set aggregates (mode() WITHIN GROUP ...) inside
--     continuous aggregate definitions.
--   * Base hypertables plenticore and idm must already exist (created by the
--     observers).
--   * A privileged role (owner of the base tables / appropriate role) to
--     create CAGGs, policies and refresh.
--
-- How to apply
-- ------------
--   psql -h HOST -U ROLE -d DBNAME -f db/long-range.sql
--
--   Run statement-by-statement (psql default auto-commit). Do NOT wrap the
--   whole script in a single transaction (psql -1 / BEGIN ... COMMIT):
--   refresh_continuous_aggregate cannot run inside a transaction block, and
--   CAGG/policy creation conflicts with wrapping everything in one txn.
--   The script itself does not call refresh_continuous_aggregate; CAGGs are
--   created WITH DATA (initial materialization = backfill). For very large
--   histories see the commented "WITH NO DATA" variant + backfill below.
--
--   Regeneration: CREATE ... IF NOT EXISTS will not change an existing CAGG.
--   If old CAGGs exist (e.g. inverted conditional-split columns, or missing
--   bat_soc_min_pos), run the commented rollback commands in section 6
--   first, then re-run this script. Grants/policies are recreated by this
--   script.
--
-- Idempotency
-- -----------
--   * CAGGs: CREATE MATERIALIZED VIEW IF NOT EXISTS ...
--   * Policies: guarded by a DO block that skips creation when a
--     policy_refresh_continuous_aggregate job already exists for the CAGG.
--   * Grants: GRANT is idempotent.
--   * Existing non-CAGG relations with the same names cause a hard error.
--
-- Aggregate convention
-- --------------------
--   * bucket   = time_bucket(...) on the UTC time axis (1d buckets are UTC
--                days; local-day alignment is out of scope).
--   * samples  = count(*) (all rows in the bucket).
--   * Numeric measurements store <col>_sum = sum(<col>) and
--     <col>_n = count(<col>); count() ignores NULLs, so nullable IDM fields
--     (heatpump_thermal_power, heatpump_perf_number) stay weighted correctly.
--     No *_avg column is stored: the weighted average across any buckets is
--     always  SUM(<col>_sum) / NULLIF(SUM(<col>_n), 0).
--   * Temperatures / SoC additionally store _min / _max; bat_cycles stores
--     _min / _max (monotonic counter: max = cumulative, max-min per bucket =
--     cycle delta). bat_soc_min_pos ignores all-zero reconnect samples
--     (bat_soc = 0) so a daily SoC band does not lose the whole day.
--   * Booleans: <active>_samples = count(*) FILTER (WHERE <active>).
--   * Modes: exact mode_<n>_samples counts (n = 0/1/2/4/8, 8 = defrost) via
--     count(*) FILTER (WHERE heatpump_operation_mode = <n>), so heating /
--     DHW / defrost runtime shares are exact at any bucket width.
--     heatpump_operation_mode_mode / heatpump_info_mode keep mode() for
--     state timelines (day-level value is necessarily approximate).
--   * Conditional splits for plenticore use the actual sign convention:
--       grid_p > 0 = feed-in/export, grid_p < 0 = grid import;
--       bat_p  > 0 = battery discharge, bat_p  < 0 = battery charge.
--     Column names match those meanings:
--       bat_charge_{sum,n}    = charging    (bat_p < 0)
--       bat_discharge_{sum,n} = discharging (bat_p > 0)
--       grid_import_{sum,n}   = grid import (grid_p < 0)
--       grid_export_{sum,n}   = feed-in     (grid_p > 0)
--     Signed sums are kept for home_p_* so Home Energy Distribution keeps
--     raw semantics.
--   * Skipped on purpose (no panel uses them, not needed in CAGGs):
--     plenticore iv_state, iv_em_state, iv_digi_in, iv_limit.
--   * All CAGGs are materialized-only (no real-time aggregation, no raw-tail
--     union): dashboards route to raw for the fresh window and accept the
--     small unsettled tail at CAGG boundaries.
--   * Out of scope: new indices, retention policies, daemon / observer init
--     changes. Compression policies for the raw tables live in a separate
--     script: db/compression.sql.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 0) Pre-flight checks: TimescaleDB >= 2.7, base tables exist, no conflicting
--    non-CAGG relations.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_version text;
  v_missing text[];
  v_name    text;
  v_caggs   text[] := ARRAY[
    'plenticore_5m', 'plenticore_1h', 'plenticore_1d',
    'idm_5m', 'idm_1h', 'idm_1d'
  ];
  r record;
BEGIN
  SELECT extversion INTO v_version
  FROM pg_extension
  WHERE extname = 'timescaledb';

  IF v_version IS NULL THEN
    RAISE EXCEPTION 'timescaledb extension is not installed in this database';
  END IF;

  IF (split_part(v_version, '.', 1)::int, split_part(v_version, '.', 2)::int) < (2, 7) THEN
    RAISE EXCEPTION
      'timescaledb % found, but >= 2.7 is required (FILTER and mode() in continuous aggregates)',
      v_version;
  END IF;
  RAISE NOTICE 'timescaledb % detected (>= 2.7 required)', v_version;

  SELECT array_agg(t) INTO v_missing
  FROM unnest(ARRAY['plenticore', 'idm']) AS t
  WHERE to_regclass(format('%I.%I', current_schema(), t)) IS NULL;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'missing base table(s) in schema %: %',
      current_schema(), array_to_string(v_missing, ', ');
  END IF;

  FOR r IN
    SELECT c.relname
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = current_schema()
      AND c.relkind = 'm'
      AND c.relname = ANY (v_caggs)
  LOOP
    IF NOT EXISTS (
      SELECT 1
      FROM timescaledb_information.continuous_aggregates ca
      WHERE ca.view_schema = current_schema()
        AND ca.view_name = r.relname
    ) THEN
      RAISE EXCEPTION '%.% exists but is not a continuous aggregate; refusing to continue',
        current_schema(), r.relname;
    END IF;
  END LOOP;
END $$;


-- ----------------------------------------------------------------------------
-- 1) Continuous aggregates (materialized-only)
--
--    Created WITH DATA, i.e. the initial creation materializes the full
--    history up to now (one-time backfill). For very large histories replace
--    WITH DATA by WITH NO DATA and run the backfill commands from section 4
--    off-peak, one CAGG at a time.
--
--    All three resolutions are computed directly from the base hypertable
--    (not hierarchical) so each one is self-contained and mode() stays
--    available at every resolution.
-- ----------------------------------------------------------------------------
CREATE MATERIALIZED VIEW IF NOT EXISTS plenticore_5m
WITH (timescaledb.continuous, timescaledb.materialized_only = true) AS
SELECT
  time_bucket('5 minutes', time) AS bucket,
  count(*) AS samples,
  sum(home_p) AS home_p_sum,
  count(home_p) AS home_p_n,
  sum(home_p_pv) AS home_p_pv_sum,
  count(home_p_pv) AS home_p_pv_n,
  sum(home_p_bat) AS home_p_bat_sum,
  count(home_p_bat) AS home_p_bat_n,
  sum(home_p_grid) AS home_p_grid_sum,
  count(home_p_grid) AS home_p_grid_n,
  sum(grid_p) AS grid_p_sum,
  count(grid_p) AS grid_p_n,
  sum(iv_p) AS iv_p_sum,
  count(iv_p) AS iv_p_n,
  sum(iv_freq) AS iv_freq_sum,
  count(iv_freq) AS iv_freq_n,
  sum(iv_cosphi) AS iv_cosphi_sum,
  count(iv_cosphi) AS iv_cosphi_n,
  sum(iv_l1_u) AS iv_l1_u_sum,
  count(iv_l1_u) AS iv_l1_u_n,
  sum(iv_l1_i) AS iv_l1_i_sum,
  count(iv_l1_i) AS iv_l1_i_n,
  sum(iv_l1_p) AS iv_l1_p_sum,
  count(iv_l1_p) AS iv_l1_p_n,
  sum(iv_l2_u) AS iv_l2_u_sum,
  count(iv_l2_u) AS iv_l2_u_n,
  sum(iv_l2_i) AS iv_l2_i_sum,
  count(iv_l2_i) AS iv_l2_i_n,
  sum(iv_l2_p) AS iv_l2_p_sum,
  count(iv_l2_p) AS iv_l2_p_n,
  sum(iv_l3_u) AS iv_l3_u_sum,
  count(iv_l3_u) AS iv_l3_u_n,
  sum(iv_l3_i) AS iv_l3_i_sum,
  count(iv_l3_i) AS iv_l3_i_n,
  sum(iv_l3_p) AS iv_l3_p_sum,
  count(iv_l3_p) AS iv_l3_p_n,
  sum(pv1_u) AS pv1_u_sum,
  count(pv1_u) AS pv1_u_n,
  sum(pv1_i) AS pv1_i_sum,
  count(pv1_i) AS pv1_i_n,
  sum(pv1_p) AS pv1_p_sum,
  count(pv1_p) AS pv1_p_n,
  sum(pv2_u) AS pv2_u_sum,
  count(pv2_u) AS pv2_u_n,
  sum(pv2_i) AS pv2_i_sum,
  count(pv2_i) AS pv2_i_n,
  sum(pv2_p) AS pv2_p_sum,
  count(pv2_p) AS pv2_p_n,
  sum(bat_u) AS bat_u_sum,
  count(bat_u) AS bat_u_n,
  sum(bat_i) AS bat_i_sum,
  count(bat_i) AS bat_i_n,
  sum(bat_p) AS bat_p_sum,
  count(bat_p) AS bat_p_n,
  sum(CASE WHEN bat_p < 0 THEN -bat_p ELSE 0 END) AS bat_charge_sum,
  count(*) FILTER (WHERE bat_p < 0) AS bat_charge_n,
  sum(CASE WHEN bat_p > 0 THEN bat_p ELSE 0 END) AS bat_discharge_sum,
  count(*) FILTER (WHERE bat_p > 0) AS bat_discharge_n,
  sum(CASE WHEN grid_p < 0 THEN -grid_p ELSE 0 END) AS grid_import_sum,
  count(*) FILTER (WHERE grid_p < 0) AS grid_import_n,
  sum(CASE WHEN grid_p > 0 THEN grid_p ELSE 0 END) AS grid_export_sum,
  count(*) FILTER (WHERE grid_p > 0) AS grid_export_n,
  sum(bat_soc) AS bat_soc_sum,
  count(bat_soc) AS bat_soc_n,
  min(bat_soc) AS bat_soc_min,
  max(bat_soc) AS bat_soc_max,
  min(bat_soc) FILTER (WHERE bat_soc > 0) AS bat_soc_min_pos,
  min(bat_cycles) AS bat_cycles_min,
  max(bat_cycles) AS bat_cycles_max
FROM plenticore
GROUP BY 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS plenticore_1h
WITH (timescaledb.continuous, timescaledb.materialized_only = true) AS
SELECT
  time_bucket('1 hour', time) AS bucket,
  count(*) AS samples,
  sum(home_p) AS home_p_sum,
  count(home_p) AS home_p_n,
  sum(home_p_pv) AS home_p_pv_sum,
  count(home_p_pv) AS home_p_pv_n,
  sum(home_p_bat) AS home_p_bat_sum,
  count(home_p_bat) AS home_p_bat_n,
  sum(home_p_grid) AS home_p_grid_sum,
  count(home_p_grid) AS home_p_grid_n,
  sum(grid_p) AS grid_p_sum,
  count(grid_p) AS grid_p_n,
  sum(iv_p) AS iv_p_sum,
  count(iv_p) AS iv_p_n,
  sum(iv_freq) AS iv_freq_sum,
  count(iv_freq) AS iv_freq_n,
  sum(iv_cosphi) AS iv_cosphi_sum,
  count(iv_cosphi) AS iv_cosphi_n,
  sum(iv_l1_u) AS iv_l1_u_sum,
  count(iv_l1_u) AS iv_l1_u_n,
  sum(iv_l1_i) AS iv_l1_i_sum,
  count(iv_l1_i) AS iv_l1_i_n,
  sum(iv_l1_p) AS iv_l1_p_sum,
  count(iv_l1_p) AS iv_l1_p_n,
  sum(iv_l2_u) AS iv_l2_u_sum,
  count(iv_l2_u) AS iv_l2_u_n,
  sum(iv_l2_i) AS iv_l2_i_sum,
  count(iv_l2_i) AS iv_l2_i_n,
  sum(iv_l2_p) AS iv_l2_p_sum,
  count(iv_l2_p) AS iv_l2_p_n,
  sum(iv_l3_u) AS iv_l3_u_sum,
  count(iv_l3_u) AS iv_l3_u_n,
  sum(iv_l3_i) AS iv_l3_i_sum,
  count(iv_l3_i) AS iv_l3_i_n,
  sum(iv_l3_p) AS iv_l3_p_sum,
  count(iv_l3_p) AS iv_l3_p_n,
  sum(pv1_u) AS pv1_u_sum,
  count(pv1_u) AS pv1_u_n,
  sum(pv1_i) AS pv1_i_sum,
  count(pv1_i) AS pv1_i_n,
  sum(pv1_p) AS pv1_p_sum,
  count(pv1_p) AS pv1_p_n,
  sum(pv2_u) AS pv2_u_sum,
  count(pv2_u) AS pv2_u_n,
  sum(pv2_i) AS pv2_i_sum,
  count(pv2_i) AS pv2_i_n,
  sum(pv2_p) AS pv2_p_sum,
  count(pv2_p) AS pv2_p_n,
  sum(bat_u) AS bat_u_sum,
  count(bat_u) AS bat_u_n,
  sum(bat_i) AS bat_i_sum,
  count(bat_i) AS bat_i_n,
  sum(bat_p) AS bat_p_sum,
  count(bat_p) AS bat_p_n,
  sum(CASE WHEN bat_p < 0 THEN -bat_p ELSE 0 END) AS bat_charge_sum,
  count(*) FILTER (WHERE bat_p < 0) AS bat_charge_n,
  sum(CASE WHEN bat_p > 0 THEN bat_p ELSE 0 END) AS bat_discharge_sum,
  count(*) FILTER (WHERE bat_p > 0) AS bat_discharge_n,
  sum(CASE WHEN grid_p < 0 THEN -grid_p ELSE 0 END) AS grid_import_sum,
  count(*) FILTER (WHERE grid_p < 0) AS grid_import_n,
  sum(CASE WHEN grid_p > 0 THEN grid_p ELSE 0 END) AS grid_export_sum,
  count(*) FILTER (WHERE grid_p > 0) AS grid_export_n,
  sum(bat_soc) AS bat_soc_sum,
  count(bat_soc) AS bat_soc_n,
  min(bat_soc) AS bat_soc_min,
  max(bat_soc) AS bat_soc_max,
  min(bat_soc) FILTER (WHERE bat_soc > 0) AS bat_soc_min_pos,
  min(bat_cycles) AS bat_cycles_min,
  max(bat_cycles) AS bat_cycles_max
FROM plenticore
GROUP BY 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS plenticore_1d
WITH (timescaledb.continuous, timescaledb.materialized_only = true) AS
SELECT
  time_bucket('1 day', time) AS bucket,
  count(*) AS samples,
  sum(home_p) AS home_p_sum,
  count(home_p) AS home_p_n,
  sum(home_p_pv) AS home_p_pv_sum,
  count(home_p_pv) AS home_p_pv_n,
  sum(home_p_bat) AS home_p_bat_sum,
  count(home_p_bat) AS home_p_bat_n,
  sum(home_p_grid) AS home_p_grid_sum,
  count(home_p_grid) AS home_p_grid_n,
  sum(grid_p) AS grid_p_sum,
  count(grid_p) AS grid_p_n,
  sum(iv_p) AS iv_p_sum,
  count(iv_p) AS iv_p_n,
  sum(iv_freq) AS iv_freq_sum,
  count(iv_freq) AS iv_freq_n,
  sum(iv_cosphi) AS iv_cosphi_sum,
  count(iv_cosphi) AS iv_cosphi_n,
  sum(iv_l1_u) AS iv_l1_u_sum,
  count(iv_l1_u) AS iv_l1_u_n,
  sum(iv_l1_i) AS iv_l1_i_sum,
  count(iv_l1_i) AS iv_l1_i_n,
  sum(iv_l1_p) AS iv_l1_p_sum,
  count(iv_l1_p) AS iv_l1_p_n,
  sum(iv_l2_u) AS iv_l2_u_sum,
  count(iv_l2_u) AS iv_l2_u_n,
  sum(iv_l2_i) AS iv_l2_i_sum,
  count(iv_l2_i) AS iv_l2_i_n,
  sum(iv_l2_p) AS iv_l2_p_sum,
  count(iv_l2_p) AS iv_l2_p_n,
  sum(iv_l3_u) AS iv_l3_u_sum,
  count(iv_l3_u) AS iv_l3_u_n,
  sum(iv_l3_i) AS iv_l3_i_sum,
  count(iv_l3_i) AS iv_l3_i_n,
  sum(iv_l3_p) AS iv_l3_p_sum,
  count(iv_l3_p) AS iv_l3_p_n,
  sum(pv1_u) AS pv1_u_sum,
  count(pv1_u) AS pv1_u_n,
  sum(pv1_i) AS pv1_i_sum,
  count(pv1_i) AS pv1_i_n,
  sum(pv1_p) AS pv1_p_sum,
  count(pv1_p) AS pv1_p_n,
  sum(pv2_u) AS pv2_u_sum,
  count(pv2_u) AS pv2_u_n,
  sum(pv2_i) AS pv2_i_sum,
  count(pv2_i) AS pv2_i_n,
  sum(pv2_p) AS pv2_p_sum,
  count(pv2_p) AS pv2_p_n,
  sum(bat_u) AS bat_u_sum,
  count(bat_u) AS bat_u_n,
  sum(bat_i) AS bat_i_sum,
  count(bat_i) AS bat_i_n,
  sum(bat_p) AS bat_p_sum,
  count(bat_p) AS bat_p_n,
  sum(CASE WHEN bat_p < 0 THEN -bat_p ELSE 0 END) AS bat_charge_sum,
  count(*) FILTER (WHERE bat_p < 0) AS bat_charge_n,
  sum(CASE WHEN bat_p > 0 THEN bat_p ELSE 0 END) AS bat_discharge_sum,
  count(*) FILTER (WHERE bat_p > 0) AS bat_discharge_n,
  sum(CASE WHEN grid_p < 0 THEN -grid_p ELSE 0 END) AS grid_import_sum,
  count(*) FILTER (WHERE grid_p < 0) AS grid_import_n,
  sum(CASE WHEN grid_p > 0 THEN grid_p ELSE 0 END) AS grid_export_sum,
  count(*) FILTER (WHERE grid_p > 0) AS grid_export_n,
  sum(bat_soc) AS bat_soc_sum,
  count(bat_soc) AS bat_soc_n,
  min(bat_soc) AS bat_soc_min,
  max(bat_soc) AS bat_soc_max,
  min(bat_soc) FILTER (WHERE bat_soc > 0) AS bat_soc_min_pos,
  min(bat_cycles) AS bat_cycles_min,
  max(bat_cycles) AS bat_cycles_max
FROM plenticore
GROUP BY 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS idm_5m
WITH (timescaledb.continuous, timescaledb.materialized_only = true) AS
SELECT
  time_bucket('5 minutes', time) AS bucket,
  count(*) AS samples,
  sum(heatpump_flow) AS heatpump_flow_sum,
  count(heatpump_flow) AS heatpump_flow_n,
  min(heatpump_flow) AS heatpump_flow_min,
  max(heatpump_flow) AS heatpump_flow_max,
  sum(heatpump_return) AS heatpump_return_sum,
  count(heatpump_return) AS heatpump_return_n,
  min(heatpump_return) AS heatpump_return_min,
  max(heatpump_return) AS heatpump_return_max,
  sum(heatpump_source) AS heatpump_source_sum,
  count(heatpump_source) AS heatpump_source_n,
  min(heatpump_source) AS heatpump_source_min,
  max(heatpump_source) AS heatpump_source_max,
  sum(heatpump_thermal_power) AS heatpump_thermal_power_sum,
  count(heatpump_thermal_power) AS heatpump_thermal_power_n,
  sum(heatpump_perf_number) AS heatpump_perf_number_sum,
  count(heatpump_perf_number) AS heatpump_perf_number_n,
  sum(heating_set) AS heating_set_sum,
  count(heating_set) AS heating_set_n,
  min(heating_set) AS heating_set_min,
  max(heating_set) AS heating_set_max,
  sum(heating_actual) AS heating_actual_sum,
  count(heating_actual) AS heating_actual_n,
  min(heating_actual) AS heating_actual_min,
  max(heating_actual) AS heating_actual_max,
  sum(freshwater_top) AS freshwater_top_sum,
  count(freshwater_top) AS freshwater_top_n,
  min(freshwater_top) AS freshwater_top_min,
  max(freshwater_top) AS freshwater_top_max,
  sum(freshwater_bottom) AS freshwater_bottom_sum,
  count(freshwater_bottom) AS freshwater_bottom_n,
  min(freshwater_bottom) AS freshwater_bottom_min,
  max(freshwater_bottom) AS freshwater_bottom_max,
  sum(buffer) AS buffer_sum,
  count(buffer) AS buffer_n,
  min(buffer) AS buffer_min,
  max(buffer) AS buffer_max,
  sum(outside) AS outside_sum,
  count(outside) AS outside_n,
  min(outside) AS outside_min,
  max(outside) AS outside_max,
  count(*) FILTER (WHERE heatpump_active) AS heatpump_active_samples,
  count(*) FILTER (WHERE heating_active) AS heating_active_samples,
  count(*) FILTER (WHERE circulation_active) AS circulation_active_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 0) AS mode_0_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 1) AS mode_1_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 2) AS mode_2_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 4) AS mode_4_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 8) AS mode_8_samples,
  mode() WITHIN GROUP (ORDER BY heatpump_operation_mode) AS heatpump_operation_mode_mode,
  mode() WITHIN GROUP (ORDER BY heatpump_info) AS heatpump_info_mode
FROM idm
GROUP BY 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS idm_1h
WITH (timescaledb.continuous, timescaledb.materialized_only = true) AS
SELECT
  time_bucket('1 hour', time) AS bucket,
  count(*) AS samples,
  sum(heatpump_flow) AS heatpump_flow_sum,
  count(heatpump_flow) AS heatpump_flow_n,
  min(heatpump_flow) AS heatpump_flow_min,
  max(heatpump_flow) AS heatpump_flow_max,
  sum(heatpump_return) AS heatpump_return_sum,
  count(heatpump_return) AS heatpump_return_n,
  min(heatpump_return) AS heatpump_return_min,
  max(heatpump_return) AS heatpump_return_max,
  sum(heatpump_source) AS heatpump_source_sum,
  count(heatpump_source) AS heatpump_source_n,
  min(heatpump_source) AS heatpump_source_min,
  max(heatpump_source) AS heatpump_source_max,
  sum(heatpump_thermal_power) AS heatpump_thermal_power_sum,
  count(heatpump_thermal_power) AS heatpump_thermal_power_n,
  sum(heatpump_perf_number) AS heatpump_perf_number_sum,
  count(heatpump_perf_number) AS heatpump_perf_number_n,
  sum(heating_set) AS heating_set_sum,
  count(heating_set) AS heating_set_n,
  min(heating_set) AS heating_set_min,
  max(heating_set) AS heating_set_max,
  sum(heating_actual) AS heating_actual_sum,
  count(heating_actual) AS heating_actual_n,
  min(heating_actual) AS heating_actual_min,
  max(heating_actual) AS heating_actual_max,
  sum(freshwater_top) AS freshwater_top_sum,
  count(freshwater_top) AS freshwater_top_n,
  min(freshwater_top) AS freshwater_top_min,
  max(freshwater_top) AS freshwater_top_max,
  sum(freshwater_bottom) AS freshwater_bottom_sum,
  count(freshwater_bottom) AS freshwater_bottom_n,
  min(freshwater_bottom) AS freshwater_bottom_min,
  max(freshwater_bottom) AS freshwater_bottom_max,
  sum(buffer) AS buffer_sum,
  count(buffer) AS buffer_n,
  min(buffer) AS buffer_min,
  max(buffer) AS buffer_max,
  sum(outside) AS outside_sum,
  count(outside) AS outside_n,
  min(outside) AS outside_min,
  max(outside) AS outside_max,
  count(*) FILTER (WHERE heatpump_active) AS heatpump_active_samples,
  count(*) FILTER (WHERE heating_active) AS heating_active_samples,
  count(*) FILTER (WHERE circulation_active) AS circulation_active_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 0) AS mode_0_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 1) AS mode_1_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 2) AS mode_2_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 4) AS mode_4_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 8) AS mode_8_samples,
  mode() WITHIN GROUP (ORDER BY heatpump_operation_mode) AS heatpump_operation_mode_mode,
  mode() WITHIN GROUP (ORDER BY heatpump_info) AS heatpump_info_mode
FROM idm
GROUP BY 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS idm_1d
WITH (timescaledb.continuous, timescaledb.materialized_only = true) AS
SELECT
  time_bucket('1 day', time) AS bucket,
  count(*) AS samples,
  sum(heatpump_flow) AS heatpump_flow_sum,
  count(heatpump_flow) AS heatpump_flow_n,
  min(heatpump_flow) AS heatpump_flow_min,
  max(heatpump_flow) AS heatpump_flow_max,
  sum(heatpump_return) AS heatpump_return_sum,
  count(heatpump_return) AS heatpump_return_n,
  min(heatpump_return) AS heatpump_return_min,
  max(heatpump_return) AS heatpump_return_max,
  sum(heatpump_source) AS heatpump_source_sum,
  count(heatpump_source) AS heatpump_source_n,
  min(heatpump_source) AS heatpump_source_min,
  max(heatpump_source) AS heatpump_source_max,
  sum(heatpump_thermal_power) AS heatpump_thermal_power_sum,
  count(heatpump_thermal_power) AS heatpump_thermal_power_n,
  sum(heatpump_perf_number) AS heatpump_perf_number_sum,
  count(heatpump_perf_number) AS heatpump_perf_number_n,
  sum(heating_set) AS heating_set_sum,
  count(heating_set) AS heating_set_n,
  min(heating_set) AS heating_set_min,
  max(heating_set) AS heating_set_max,
  sum(heating_actual) AS heating_actual_sum,
  count(heating_actual) AS heating_actual_n,
  min(heating_actual) AS heating_actual_min,
  max(heating_actual) AS heating_actual_max,
  sum(freshwater_top) AS freshwater_top_sum,
  count(freshwater_top) AS freshwater_top_n,
  min(freshwater_top) AS freshwater_top_min,
  max(freshwater_top) AS freshwater_top_max,
  sum(freshwater_bottom) AS freshwater_bottom_sum,
  count(freshwater_bottom) AS freshwater_bottom_n,
  min(freshwater_bottom) AS freshwater_bottom_min,
  max(freshwater_bottom) AS freshwater_bottom_max,
  sum(buffer) AS buffer_sum,
  count(buffer) AS buffer_n,
  min(buffer) AS buffer_min,
  max(buffer) AS buffer_max,
  sum(outside) AS outside_sum,
  count(outside) AS outside_n,
  min(outside) AS outside_min,
  max(outside) AS outside_max,
  count(*) FILTER (WHERE heatpump_active) AS heatpump_active_samples,
  count(*) FILTER (WHERE heating_active) AS heating_active_samples,
  count(*) FILTER (WHERE circulation_active) AS circulation_active_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 0) AS mode_0_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 1) AS mode_1_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 2) AS mode_2_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 4) AS mode_4_samples,
  count(*) FILTER (WHERE heatpump_operation_mode = 8) AS mode_8_samples,
  mode() WITHIN GROUP (ORDER BY heatpump_operation_mode) AS heatpump_operation_mode_mode,
  mode() WITHIN GROUP (ORDER BY heatpump_info) AS heatpump_info_mode
FROM idm
GROUP BY 1;

-- ----------------------------------------------------------------------------
-- 2) Refresh policies (idempotent: skipped if a refresh policy job already
--    exists for the CAGG).
--
--    start_offset is a catch-up safety margin after downtime/job delay;
--    buckets older than start_offset are not touched again by scheduled
--    refreshes (settled history stays as-is). Buckets newer than end_offset
--    are skipped (unsettled tail; accepted).
--    job.hypertable_name is matched against both the CAGG view name and its
--    materialization hypertable name to stay robust across TimescaleDB
--    versions.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  r       record;
  v_rel   regclass;
  v_mat   text;
BEGIN
  FOR r IN
    SELECT *
    FROM (VALUES
      ('plenticore_5m', INTERVAL '3 hours', INTERVAL '5 minutes',  INTERVAL '10 minutes'),
      ('plenticore_1h', INTERVAL '2 days',  INTERVAL '10 minutes', INTERVAL '30 minutes'),
      ('plenticore_1d', INTERVAL '7 days',  INTERVAL '1 hour',     INTERVAL '6 hours'),
      ('idm_5m',        INTERVAL '3 hours', INTERVAL '5 minutes',  INTERVAL '10 minutes'),
      ('idm_1h',        INTERVAL '2 days',  INTERVAL '10 minutes', INTERVAL '30 minutes'),
      ('idm_1d',        INTERVAL '7 days',  INTERVAL '1 hour',     INTERVAL '6 hours')
    ) AS t(view_name, start_offset, end_offset, schedule_interval)
  LOOP
    SELECT ca.materialization_hypertable_name
      INTO v_mat
      FROM timescaledb_information.continuous_aggregates ca
      WHERE ca.view_schema = current_schema()
        AND ca.view_name = r.view_name;

    IF v_mat IS NULL THEN
      RAISE WARNING 'continuous aggregate % not found in schema %; skipping policy',
        r.view_name, current_schema();
      CONTINUE;
    END IF;

    IF EXISTS (
      SELECT 1
      FROM timescaledb_information.jobs j
      WHERE j.proc_name = 'policy_refresh_continuous_aggregate'
        AND j.hypertable_name IN (r.view_name, v_mat)
    ) THEN
      RAISE NOTICE 'refresh policy for % already exists; skipping', r.view_name;
      CONTINUE;
    END IF;

    v_rel := format('%I.%I', current_schema(), r.view_name)::regclass;

    PERFORM add_continuous_aggregate_policy(
      continuous_aggregate => v_rel,
      start_offset         => r.start_offset,
      end_offset           => r.end_offset,
      schedule_interval    => r.schedule_interval
    );

    RAISE NOTICE 'created refresh policy for % (start %, end %, every %)',
      r.view_name, r.start_offset, r.end_offset, r.schedule_interval;
  END LOOP;
END $$;


-- ----------------------------------------------------------------------------
-- 3) Grants for the Grafana PostgreSQL datasource role.
--
--    Adjust v_roles if the Grafana datasource connects as a role other than
--    'grafana'. Non-existent roles are skipped with a notice. GRANT is
--    idempotent. If Grafana already connects as the CAGG owner, no grant is
--    needed.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_caggs text[] := ARRAY[
    'plenticore_5m', 'plenticore_1h', 'plenticore_1d',
    'idm_5m', 'idm_1h', 'idm_1d'
  ];
  v_roles text[] := ARRAY['grafana'];  -- edit: role(s) used by the Grafana datasource
  v_role  text;
  v_cagg  text;
BEGIN
  FOREACH v_role IN ARRAY v_roles LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_role) THEN
      RAISE NOTICE 'role % does not exist; skipping GRANT', v_role;
      CONTINUE;
    END IF;
    FOREACH v_cagg IN ARRAY v_caggs LOOP
      EXECUTE format('GRANT SELECT ON %I.%I TO %I',
                     current_schema(), v_cagg, v_role);
    END LOOP;
    RAISE NOTICE 'granted SELECT on all long-range CAGGs to %', v_role;
  END LOOP;
END $$;


-- ----------------------------------------------------------------------------
-- 4) One-time backfill (commented; manual, off-peak)
--
--    Only needed when a CAGG was created WITH NO DATA, or to re-materialize
--    after a long outage / policy gap. refresh_continuous_aggregate cannot run
--    inside a transaction block and can take a while over full raw history.
--    NULL as start = beginning of history, now() as end.
--    Safe to re-run (refresh is idempotent).
-- ----------------------------------------------------------------------------
-- CALL refresh_continuous_aggregate('plenticore_5m', NULL, now());
-- CALL refresh_continuous_aggregate('plenticore_1h', NULL, now());
-- CALL refresh_continuous_aggregate('plenticore_1d', NULL, now());
-- CALL refresh_continuous_aggregate('idm_5m',        NULL, now());
-- CALL refresh_continuous_aggregate('idm_1h',        NULL, now());
-- CALL refresh_continuous_aggregate('idm_1d',        NULL, now());


-- ----------------------------------------------------------------------------
-- 5) Verification queries (commented; manual)
-- ----------------------------------------------------------------------------
-- -- expect extversion >= 2.7
-- SELECT extversion FROM pg_extension WHERE extname = 'timescaledb';
--
-- -- expect 6 rows, all materialized_only = true
-- SELECT view_schema, view_name, materialized_only
-- FROM timescaledb_information.continuous_aggregates
-- ORDER BY view_name;
--
-- -- expect 6 refresh policy jobs with the schedule_interval from section 2
-- SELECT job_id, application_name, schedule_interval, hypertable_name, config
-- FROM timescaledb_information.jobs
-- WHERE proc_name = 'policy_refresh_continuous_aggregate'
-- ORDER BY job_id;
--
-- -- spot-check weighted average vs raw for a known day (plenticore):
-- SELECT
--   (SELECT SUM(home_p_pv_sum) / NULLIF(SUM(home_p_pv_n), 0)
--      FROM plenticore_1h
--     WHERE bucket >= '2026-01-01 00:00+00' AND bucket < '2026-01-02 00:00+00') AS cagg_avg,
--   (SELECT AVG(home_p_pv)
--      FROM plenticore
--     WHERE time >= '2026-01-01 00:00+00' AND time < '2026-01-02 00:00+00') AS raw_avg;
--
-- -- spot-check conditional energy sums vs raw for the same day:
-- SELECT
--   (SELECT SUM(bat_charge_sum) * 10 / 3600 FROM plenticore_1h
--     WHERE bucket >= '2026-01-01 00:00+00' AND bucket < '2026-01-02 00:00+00') AS cagg_charge_wh,
--   (SELECT SUM(CASE WHEN bat_p < 0 THEN -bat_p ELSE 0 END) * 10 / 3600
--      FROM plenticore
--     WHERE time >= '2026-01-01 00:00+00' AND time < '2026-01-02 00:00+00') AS raw_charge_wh,
--   (SELECT SUM(grid_export_sum) * 10 / 3600 FROM plenticore_1h
--     WHERE bucket >= '2026-01-01 00:00+00' AND bucket < '2026-01-02 00:00+00') AS cagg_export_wh,
--   (SELECT SUM(CASE WHEN grid_p > 0 THEN grid_p ELSE 0 END) * 10 / 3600
--      FROM plenticore
--     WHERE time >= '2026-01-01 00:00+00' AND time < '2026-01-02 00:00+00') AS raw_export_wh;


-- ----------------------------------------------------------------------------
-- 6) Rollback / down migration / regeneration step (commented; manual)
--
--    Remove policies first, then drop the CAGGs. No index rollback needed
--    (no new indexes were created). For regeneration, run these commands,
--    then re-run this script from the top.
-- ----------------------------------------------------------------------------
-- SELECT remove_continuous_aggregate_policy('plenticore_5m');
-- SELECT remove_continuous_aggregate_policy('plenticore_1h');
-- SELECT remove_continuous_aggregate_policy('plenticore_1d');
-- SELECT remove_continuous_aggregate_policy('idm_5m');
-- SELECT remove_continuous_aggregate_policy('idm_1h');
-- SELECT remove_continuous_aggregate_policy('idm_1d');
--
-- DROP MATERIALIZED VIEW IF EXISTS plenticore_5m;
-- DROP MATERIALIZED VIEW IF EXISTS plenticore_1h;
-- DROP MATERIALIZED VIEW IF EXISTS plenticore_1d;
-- DROP MATERIALIZED VIEW IF EXISTS idm_5m;
-- DROP MATERIALIZED VIEW IF EXISTS idm_1h;
-- DROP MATERIALIZED VIEW IF EXISTS idm_1d;
