# Long-range visualization plan (Plenticore + IDM)

## Goal

Support longer time intervals in Grafana visualizations without slow queries or unreadable charts.

Two problems to solve:

1. **DB/query performance for long ranges** – dashboards query raw 10s samples over the full selected range; there are no continuous aggregates. (TimescaleDB's default hypertable time index already exists; no extra indices are planned.)
2. **Grafana readability for long ranges** – panels plot bucketed/unsmoothed points as-is, some panels hard-code intervals (`30m`/`30min`/`5s`), and long-range activity/mode views collapse information.

This document is a plan only. No implementation is started by this document.

## Deliverables

- `db/long-range.sql` — idempotent migration creating the six continuous aggregates, refresh policies, grants, and commented backfill/rollback commands.
- `grafana/overview.json`, `grafana/near-time.json`, `grafana/long-term.json` — new Grafana v2 dashboard JSONs replacing `grafana/plenticore.json` and `grafana/idm.json`.
- README/documentation updates as needed.

## Current state (observed)

### Ingestion / schema
- Polling is fixed at 10s in both observers (`home-observe/plenticore.scm`, `home-observe/idm.scm`) → ~8.6k rows/day/table, unbounded growth.
- Tables are created on first run as Timescale hypertables (`init` in each observer), but there are no continuous aggregates, compression/retention policies, or explicit index DDL in code. TimescaleDB's default hypertable time index exists.
- `idm.init` already uses `CREATE TABLE IF NOT EXISTS` + `ALTER TABLE ... ADD COLUMN IF NOT EXISTS` for schema evolution; plenticore has only `CREATE TABLE IF NOT EXISTS`.
- `README.org` documents schema but not DB maintenance (aggregates/policies).

### Grafana
- Both `grafana/plenticore.json` and `grafana/idm.json` are now Grafana v2 app-format dashboard JSON (`apiVersion: dashboard.grafana.app/v2`, `spec.elements`, `spec.variables`, `metadata`), not classic dashboard JSON. Both have `spec.variables: []`, default `now-6h`, browser timezone, and PostgreSQL datasource UID `dfivenv2iqdc0d`.
- **Plenticore** (`grafana/plenticore.json`, 14 panels):
  - Time-series panels query raw `plenticore` with `time_bucket('$__interval', time) ... avg()/min()/sum() ... group by 1` and `$__timeFilter(time)`.
  - Long-range pain points:
    - every query scans raw 10s rows for the selected range (no pre-aggregation).
    - hard-coded bucket intervals: `PV Energy Distribution` (barchart) has `interval: "30m"` and `maxDataPoints: 100`; `Home Energy Distribution` (timeseries with bar style) has `interval: "30min"` and `maxDataPoints: 100`.
    - `maxDataPoints` is otherwise inconsistent: `400` on `Home Power Usage`/`PV Power`, `800` on `Battery Usage`, unset on most others; no smoothing controls.
    - energy panels use `sum(power) * $__interval_ms / 360000000` (dimensionally wrong: result scales with interval; not merely coupled to 10s sampling); total stat panels (`Total produced PV Energy`, `Total PV Energy Distribution`, `Total Home Energy Distribution`) use `sum(power) / 360` and full-range raw scans.
    - conditional filters before aggregation: `PV Power Usage`, `PV Energy Distribution`, and `Total PV Energy Distribution` use `WHERE bat_p < 0` and `WHERE grid_p > 0` for battery charging / grid feed-in. CAGGs must preserve these conditional splits with matching names.
    - `Battery Charge` gauge is already fixed to latest raw (`order by time desc limit 1` within `$__timeFilter(time)`).
- **IDM** (`grafana/idm.json`, 9 panels): same raw `time_bucket('$__interval', ...)` pattern.
  - Panels: `Heatpump Temperatures`, `Wärmepumpe Anforderung`, `Außentemperatur`, `Heatpump Runtimes`, `Heating Temperatures`, `Arbeitszahl`, `Live Arbeitszahl`, `Temperatur Übersicht`, `Buffer Temperatures`.
  - `Heatpump Runtimes` has `queryOptions.interval: "5s"` (below the 10s sample rate → unnecessary density/noise) and uses `bool_and(...)` per bucket; over long ranges this collapses to “always/never” and hides duty cycle.
  - `Wärmepumpe Anforderung` buckets with `mode() WITHIN GROUP (ORDER BY ...)` over `$__interval`; reasonable for near-time, but scans raw rows and loses “how often” on long ranges.
  - `Live Arbeitszahl` and `Temperatur Übersicht` stat panels currently query a `time_bucket` series and rely on Grafana reduce/last behavior instead of a single raw latest row.

## Plan

### 1) DB / ingestion side (make long ranges fast)

#### 1.1 Migration script only (no `init` changes)
- Add a single idempotent SQL migration script in the repo (`db/long-range.sql`).
- Apply manually with a privileged DB role (`psql ... -f db/long-range.sql`).
- **Do not** add any of this SQL to observer `init` code (`home-observe/plenticore.scm` / `home-observe/idm.scm` remain unchanged).
- Include commented one-time backfill commands in the script.
- Existing CAGGs must be dropped and recreated when conditional column definitions change; `CREATE MATERIALIZED VIEW IF NOT EXISTS` does not alter them.
- No new indices: rely on existing TimescaleDB time indexes.

#### 1.2 Continuous aggregates (primary fix)
Create continuous aggregates (CAGGs) as the main long-range performance fix.

- Use **materialized-only** CAGGs, and specify it explicitly:
  `WITH (timescaledb.continuous, timescaledb.materialized_only = true)` (do not rely on version defaults).
- Do not use real-time aggregation (`materialized_only=false`) and do not add a raw-tail union.
- Rationale: dashboards route to raw for the fresh window (<2d) and to CAGGs for settled ranges; a small unsettled tail at a CAGG boundary is acceptable.
- **TimescaleDB version requirement:** continuous aggregates support all PostgreSQL aggregate functions from TimescaleDB v2.7, including ordered-set aggregates (`mode() WITHIN GROUP (ORDER BY ...)`) and `FILTER` (confirmed in official docs). Require `extversion >= 2.7` on the target DB; record/verify version in rollout.
- Common columns:
  - `bucket` (time column) = `time_bucket(...)`, UTC-aligned (1d buckets are UTC days; local-day alignment is out of scope, accepted).
  - `samples` = `count(*)` (all rows in bucket).
- **Aggregate convention:**
  - Store sums and non-null counts so rollups are weighted and gaps are not overcounted:
    - for numeric measurements: `<col>_sum = sum(<col>)`, `<col>_n = count(<col>)`.
    - weighted average across any source/bucket: `SUM(<col>_sum) / NULLIF(SUM(<col>_n), 0)`.
    - `count(<col>)` ignores NULLs, so nullable fields (IDM `heatpump_thermal_power`, `heatpump_perf_number`) are weighted correctly.
  - Extras: `<col>_avg`/`_min`/`_max` where useful (e.g. `bat_soc_avg/min/max`, temperature min/max); `bat_cycles_max = max(bat_cycles)` (monotonic counter).
  - Booleans: `<active>_samples = count(*) FILTER (WHERE <active>)`; optional `bool_and`/`bool_or` only if narrow always-on/off views need them (FILTER is supported in CAGG v2.7+).
  - State/categorical fields: skip bit/state columns in CAGG definitions unless a panel uses them.

**Plenticore** (`plenticore_5m`, `plenticore_1h`, `plenticore_1d`; buckets 5 min / 1 h / 1 day):
- Sum/count for numeric measurements (home/iv/pv/bat/grid power, voltage, current, freq, cosphi, soc, etc. as needed).
- Conditional splits required by existing panels; column names match the physical sign convention
  (`grid_p > 0` = feed-in/export, `grid_p < 0` = grid import; `bat_p > 0` = discharge, `bat_p < 0` = charge):
  - `bat_charge_sum = sum(CASE WHEN bat_p < 0 THEN -bat_p ELSE 0 END)`
  - `bat_charge_n = count(*) FILTER (WHERE bat_p < 0)`
  - `bat_discharge_sum = sum(CASE WHEN bat_p > 0 THEN bat_p ELSE 0 END)`
  - `bat_discharge_n = count(*) FILTER (WHERE bat_p > 0)`
  - `grid_import_sum = sum(CASE WHEN grid_p < 0 THEN -grid_p ELSE 0 END)`
  - `grid_import_n = count(*) FILTER (WHERE grid_p < 0)`
  - `grid_export_sum = sum(CASE WHEN grid_p > 0 THEN grid_p ELSE 0 END)`
  - `grid_export_n = count(*) FILTER (WHERE grid_p > 0)`
- Keep signed sums for `home_p_bat`/`home_p_grid` so `Home Energy Distribution` / `Home Energy Total` still match raw semantics.
- Extras: `bat_soc_avg/min/max`, `bat_cycles_max`.
- Example subset:

```sql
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
  sum(CASE WHEN bat_p < 0 THEN -bat_p ELSE 0 END) AS bat_charge_sum,
  count(*) FILTER (WHERE bat_p < 0) AS bat_charge_n,
  sum(CASE WHEN bat_p > 0 THEN bat_p ELSE 0 END) AS bat_discharge_sum,
  count(*) FILTER (WHERE bat_p > 0) AS bat_discharge_n,
  sum(CASE WHEN grid_p < 0 THEN -grid_p ELSE 0 END) AS grid_import_sum,
  count(*) FILTER (WHERE grid_p < 0) AS grid_import_n,
  sum(CASE WHEN grid_p > 0 THEN grid_p ELSE 0 END) AS grid_export_sum,
  count(*) FILTER (WHERE grid_p > 0) AS grid_export_n,
  avg(bat_soc) AS bat_soc_avg,
  min(bat_soc) AS bat_soc_min,
  max(bat_soc) AS bat_soc_max,
  min(bat_soc) FILTER (WHERE bat_soc > 0) AS bat_soc_min_pos,
  max(bat_cycles) AS bat_cycles_max
FROM plenticore
GROUP BY 1;
```

**IDM** (`idm_5m`, `idm_1h`, `idm_1d`; buckets 5 min / 1 h / 1 day):
- Sum/count for flow/return/source/thermal_power/perf_number/heating_set/actual/freshwater_top/bottom/buffer/outside (power/COP fields nullable-aware via `_n`).
- Duty cycle: `heatpump_active_samples`, `heating_active_samples`, `circulation_active_samples` via `count(*) FILTER (WHERE <active>)`.
- Mode runtime counts for long-term/defrost breakdowns: `mode_0_samples`, `mode_1_samples`, `mode_2_samples`, `mode_4_samples`, `mode_8_samples` via `count(*) FILTER (WHERE heatpump_operation_mode = <n>)` (mode values 0/1/2/4/8 as decoded in the existing dashboard; 8 = Abtauen/defrost). This makes heating/DHW/defrost runtime shares exact without relying on `mode()` over long buckets.
- `heatpump_operation_mode` / `heatpump_info`: keep `mode() WITHIN GROUP (ORDER BY ...)` in `5m` (and `1h` if useful) – supported in TimescaleDB v2.7+; treat day-level mode as approximate. Future improvement can add per-reason counts based on 5m buckets if detailed reason shares are needed.
- Temperature min/max extras where long-term bands need them.

#### 1.3 Refresh policies (tight, with catch-up safety margin)
Refresh only the recent window; buckets older than `start_offset` are not touched again by scheduled refreshes (settled history stays as-is). Buckets newer than `end_offset` are skipped (unsettled tail; accepted). `start_offset` is a catch-up safety margin after downtime/job delay (re-refresh of that recent window is idempotent; cost is trivial for these sizes).

| CAGG | start_offset | end_offset | schedule_interval |
|---|---:|---:|---:|
| `*_5m` | 3 h | 5 min | 10 min |
| `*_1h` | 2 d | 10 min | 30 min |
| `*_1d` | 7 d | 1 h | 6 h |

Notes:
- 5m policy meaning: refresh every 10 min, covering the last 3 h except the newest 5 min.
- Larger `start_offset` only increases the recent re-scan window for catch-up; it does not reprocess old settled history.
- Daily CAGG tail is larger in wall-clock terms: current day is not materialized until after midnight + `end_offset` + next schedule (up to ~7 h). Accepted; near-time panels avoid the 1d CAGG below 90d.

#### 1.4 Backfill / ops (documented migration behavior)
- **Transaction constraint:** CAGG creation/refresh can conflict with wrapping the whole script in a transaction block (e.g. `psql -1`). `refresh_continuous_aggregate` cannot run inside a transaction block. Run `psql ... -f db/long-range.sql` statement-by-statement (default auto-commit), or create CAGGs with `WITH NO DATA` during setup and refresh separately.
- **Idempotency:**
  - CAGGs use `CREATE MATERIALIZED VIEW IF NOT EXISTS ...`.
  - Policy creation (`add_continuous_aggregate_policy`) is not naturally idempotent. Guard each call in a `DO` block that checks `timescaledb_information.jobs` for an existing `policy_refresh_continuous_aggregate` job for that CAGG, or otherwise skips if already present.
  - Backfill commands remain commented/hand-run and safe to re-run (idempotent refresh).
- **One-time backfill:** after creating CAGGs and policies, run an off-peak refresh per CAGG, e.g. `CALL refresh_continuous_aggregate('<cagg>', NULL, now());` (full materialized history up to now); refresh over full raw history costs more than incremental policy windows, so run manually off-peak. New data after `start_offset` is handled by the policy.
- **Privileges:** creating CAGGs/policies/refreshing requires DB privileges (owner/appropriate role). If the Grafana DB role differs from the CAGG owner/daemon role, add `GRANT SELECT ON <cagg> TO <grafana_role>` for all six CAGGs in the script.
- **Rollback/down migration:** document removal commands (`SELECT remove_continuous_aggregate_policy('<cagg>');` then `DROP MATERIALIZED VIEW IF EXISTS <cagg>;` for each CAGG). No index rollback needed (no new indexes).
- **Version check:** confirm `SELECT extversion FROM pg_extension WHERE extname='timescaledb';` >= 2.7 before applying (needed for `mode()` ordered-set aggregate and `FILTER` in CAGG definitions).
- Compression/retention policies are out of scope for this change (CAGGs are the main fix) and can be added later in the same script style if needed.

### 2) Grafana side (make long ranges readable + use aggregates)

#### 2.1 Shared range variables (Option B) – reused by all panels
Define dashboard constant variables in both dashboards' v2 `spec.variables` (and in the new dashboard JSONs) so every panel shares the same cutoffs:

- `raw_max_s` = `172800` (2d)
- `cagg_5m_max_s` = `604800` (7d)
- `cagg_1h_max_s` = `7776000` (90d)

Routing rule (range = `$__unixEpochTo() - $__unixEpochFrom()`, in seconds; interpolate with raw/`${var:raw}` formatting as needed):

- `< raw_max_s` (0–2d) → raw table
- `>= raw_max_s` and `< cagg_5m_max_s` (2d–7d) → `*_5m`
- `>= cagg_5m_max_s` and `< cagg_1h_max_s` (7d–90d) → `*_1h`
- `>= cagg_1h_max_s` (90d+) → `*_1d`

Notes:
- 90d+ resolves to daily CAGG → at most one point per day; that is intended for long-term/seasonal views. Ranges below 90d stay at 1h or finer.
- The small unsettled tail at a CAGG boundary may be missing; this is accepted (no real-time CAGG, no raw-tail union). Daily CAGG lag can be up to ~1 day plus refresh delay.
- Variables must exist in every dashboard that uses the query pattern; both current files are v2 format so add them under `spec.variables`.
- Long-term dashboard displays in UTC so daily buckets align with visible day boundaries; overview and near-time use browser timezone.

#### 2.2 Query pattern (Option B, mutually exclusive branches)
Use the same source-selection shape per panel; only metric expressions change. Source branches emit `(bucket, <metric>_sum, <metric>_n)`; outer query re-buckets and computes weighted values:

```sql
SELECT time_bucket('$__interval', bucket) AS "time",
       SUM(home_p_pv_sum) / NULLIF(SUM(home_p_pv_n), 0) AS "PV"
FROM (
  SELECT time AS bucket,
         home_p_pv AS home_p_pv_sum,
         1::bigint AS home_p_pv_n
  FROM plenticore
  WHERE $__timeFilter(time)
    AND ($__unixEpochTo() - $__unixEpochFrom()) < ${raw_max_s}

  UNION ALL
  SELECT bucket, home_p_pv_sum, home_p_pv_n
  FROM plenticore_5m
  WHERE $__timeFilter(bucket)
    AND ($__unixEpochTo() - $__unixEpochFrom()) >= ${raw_max_s}
    AND ($__unixEpochTo() - $__unixEpochFrom()) < ${cagg_5m_max_s}

  UNION ALL
  SELECT bucket, home_p_pv_sum, home_p_pv_n
  FROM plenticore_1h
  WHERE $__timeFilter(bucket)
    AND ($__unixEpochTo() - $__unixEpochFrom()) >= ${cagg_5m_max_s}
    AND ($__unixEpochTo() - $__unixEpochFrom()) < ${cagg_1h_max_s}

  UNION ALL
  SELECT bucket, home_p_pv_sum, home_p_pv_n
  FROM plenticore_1d
  WHERE $__timeFilter(bucket)
    AND ($__unixEpochTo() - $__unixEpochFrom()) >= ${cagg_1h_max_s}
) s
GROUP BY 1
ORDER BY 1;
```

Notes:
- Raw branch uses the same `_sum`/`_n` shape; for NULL-capable raw columns use `CASE WHEN col IS NULL THEN 0 ELSE 1 END` as `_n`.
- Conditional metrics use the same expressions in raw and CAGGs: e.g. raw branch selects `CASE WHEN bat_p < 0 THEN -bat_p ELSE 0 END AS bat_charge_sum` and `CASE WHEN bat_p < 0 THEN 1 ELSE 0 END AS bat_charge_n`; CAGG stores the precomputed equivalents. Never filter CAGG rows afterwards by `bat_p < 0`.
- Keep this pattern consistent across panels; use explicit metric column mapping per panel.
- “Latest value” / live stat panels must **not** use this pattern; they should query raw (`ORDER BY time DESC LIMIT 1`, or latest non-null where fields are nullable).

#### 2.3 Energy math (sample-count/weighted, no interval-scaling bug)
- Energy must be computed from stored power sums, not from `sum(power) * $__interval_ms / ...`:
  - per displayed bucket: `SUM(power_sum) * 10 / 3600` = Wh per bucket (or `/1000` for kWh).
  - total in selected range: aggregate `SUM(power_sum) * 10 / 3600` across the selected source rows (same source-selection rule/range branches), without outer `time_bucket`; avoids endpoint/partial-bucket issues.
  - 10s is the current fixed poll interval; sum × 10s is exact sample-and-hold semantics and does not fabricate energy when samples are missing. If polling interval is ever made configurable, store the period or normalize from sample counts.
- Weighted average across source buckets: `SUM(col_sum) / NULLIF(SUM(col_n), 0)` (never unweighted average of averages).
- Replace/verify existing formulas:
  - `sum(power) / 360` (Wh at 10s) matches new `SUM(power_sum) * 10 / 3600`; convert consistently to Wh/kWh and fix labels.
  - `sum(power) * $__interval_ms / 360000000` is wrong (scales with interval); replace with sum-based energy.
- Conditional splits (`bat_charge_sum`, `bat_discharge_sum`, `grid_import_sum`, `grid_export_sum`) use the same energy formula and preserve existing panel semantics.
- Total stat panels must use the same source-selection rule and direct sum over the selected range so they do not full-scan raw on long ranges. Missing CAGG tail means totals omit the small unsettled tail (accepted); if exact recent totals are needed, use raw for the small window.
- Energy-on-average if needed for a per-bucket power panel: display weighted average `SUM(power_sum)/SUM(power_n)` (W), with energy derived from sums only.

#### 2.4 Smoothing / readability
- Set `maxDataPoints` consistently (~800–1200) for time-series panels so `$__interval` scales point density.
- Remove/fix hard-coded `interval: "30m"` / `"30min"` (`PV Energy Distribution`, `Home Energy Distribution`) and `interval: "5s"` (`Heatpump Runtimes`); use `auto` (with a sensible min where needed).
- Add moving average for volatile series (PV/grid/battery power, COP, outside temp) via Grafana transform or SQL window over buckets; keep raw/bucketed series visible as appropriate.
- Use `step` interpolation for state/mode/duty-cycle, `linear` (or smooth) for temperatures and averaged power as semantically appropriate.
- Set null handling deliberately (`spanNulls` only where gaps are expected).
- Long-range bar charts: daily/weekly buckets (from `1d`/`1h` CAGG), not fixed 30m.

#### 2.5 IDM-specific fixes
- `Heatpump Runtimes`: replace/augment activity `bool_and(...)` with weighted duty cycle for long ranges:
  `SUM(heatpump_active_samples) / NULLIF(SUM(samples), 0) * 100 AS "Wärmepumpe %"` (same for heating/circulation); keep `bool_and`/`bool_or` only for narrow “always on/off” views if needed. For near-time state timeline, use `bool_or` or a duty-cycle threshold instead of `bool_and` (which marks a bucket off if any sample is off), and remove the `5s` interval.
- `Wärmepumpe Anforderung`: keep the `mode()` state-timeline for short/medium ranges; for long-term stats use stacked daily runtime by mode from the exact `mode_*_samples` counts (and future per-reason counts for detailed reason shares; not long-bucket `mode()`).
- `Live Arbeitszahl` / `Temperatur Übersicht`: make live stats read raw latest non-null values (`ORDER BY time DESC LIMIT 1`, filtering nulls for nullable fields) rather than time-bucket series; overview/now panels should not depend on time picker.

#### 2.6 Shared visual conventions
- Units: power in W, energy in **kWh** (stat totals and stacked bars, not raw watt-hours with huge numbers), temperatures °C, COP as a dimensionless ratio (2 decimals), runtime in h, duty cycle in %.
- Keep color semantics consistent across all three dashboards (e.g. PV, battery, grid, heatpump temperatures) and set deliberate axis min/max/units and legends.
- Avoid dual-axis charts for COP vs outside temperature; use a separate panel or Grafana’s XY/scatter chart.
- For long-term panels use **fixed bucket widths** (`time_bucket('1 day', bucket)`, `'1 week'`, etc.) instead of `$__interval` so bars do not change width with panel size/range; use explicit bucket widths for daily/weekly/long-term panels, and `$__interval` only for near-time variable-resolution panels (or keep daily/weekly fixed in near-time too when the panel is semantic).
- Do not mask data gaps globally; use `spanNulls` only where gaps are expected. Keep observer outages visible via null gaps and an overview staleness indicator.

### 3) Dashboard restructure

Deliverable: **three new dashboard JSON files in Grafana v2 app format** (matching the pulled `plenticore.json`/`idm.json` schema), replacing the current two device dashboards:

- `grafana/overview.json` — new
- `grafana/near-time.json` — new
- `grafana/long-term.json` — new
- remove/replace `grafana/plenticore.json` and `grafana/idm.json` in the repo (the two old files no longer remain as separate dashboards).

Use unique deterministic v2 `metadata.name` / `metadata.uid` for each new dashboard, preserve the PostgreSQL datasource reference UID (`dfivenv2iqdc0d`, type `grafana-postgresql-datasource`) and query shape under `spec.elements[*].spec.data.spec.queries[*].spec.query.spec.rawSql` / `queryOptions`. Define shared constant variables in each new dashboard's `spec.variables`. Add cross-dashboard links (`overview` ↔ `near-time` ↔ `long-term`, carrying time range with `${__url_time_range}`), organize panels into rows/sections, and keep each dashboard focused (~12–16 panels max).

#### A. `overview` (live, PV + heatpump, no time-picker dependency)
- Purpose: at-a-glance current state only. Hide time picker (`hideTimepicker: true`), auto-refresh ~10–30s.
- Mixed Plenticore + IDM panels, all latest-value / “now” (raw `ORDER BY time DESC LIMIT 1`, latest non-null for nullable fields such as COP/thermal power). No `$__timeFilter`-driven series, no CAGGs.
- Examples: current PV total/per-string, battery SoC/power, grid import/export, home consumption; heatpump active + flow/return/source/outside temps, DHW/buffer temps, current COP/thermal power; **data-age/staleness stats** (`now() - max(time)` per table) with thresholds to expose observer outages; current mode/defrost indicator.
- Keep it compact (single screen); no time-series panels here.

#### B. `near-time` / detail (most current panels)
- Purpose: operational troubleshooting over selectable ranges (15m .. up to years; default ~24h), auto-refresh ~30s–1m.
- Uses Option B + shared 2d/7d/90d threshold variables. Ports the useful existing Plenticore/IDM panels, with fixes: no hard-coded 30m/5s, `interval=auto`, `maxDataPoints` ~800–1200, duty-cycle % for activity, consistent weighted/energy math/units, deliberate null handling.
- Curate rather than blindly copy: move live gauges/stat panels (`Current Power Provided`, `Current Power Used`, `Battery Charge`) to `overview`; repurpose/remove odd stat panels (`Battery Usage`, `Battery Cycle`) into meaningful time-series/overview stats; group into rows (PV & battery, grid/home energy, heatpump temperatures/COP, runtimes & mode/reason).
- Use positive stacked components for energy distributions (direct PV, battery discharge, grid import from conditional sums) instead of signed `home_p_bat`/`home_p_grid` bars; keep total energy stats in a compact row with consistent kWh units.
- This is where raw↔CAGG switching lives (2d/7d/90d limits).

#### C. `long-term` / seasonal stats
- Purpose: months/years, trend/seasonal analysis. Default 90d–1y, auto-refresh off or ~5m, timezone UTC.
- Range lands on `*_1d` by rule (7d–90d on `*_1h` when zoomed/overview); use fixed daily/weekly/monthly buckets, smoothed where useful.
- Focus on aggregated statistics, not instant values. Uses sum/count/min/max CAGG columns and conditional sum/mode-sample columns. Start with a compact KPI stat row (total PV yield, self-consumption/self-sufficiency %, total thermal energy, runtime hours, average COP, battery cycles), then grouped rows for PV/energy, battery, grid, heatpump, temperatures, run-reason shares.

### 4) Suggested long-term visualizations (dashboard C)

- **PV/energy:** daily (and monthly) kWh stacked bars (positive direct/battery discharge/grid import from conditional sums), 7-day moving-average yield overlay/line, self-consumption % and self-sufficiency %, monthly totals table (month, PV yield, direct/battery/grid, heatpump thermal). Use fixed daily/weekly buckets.
- **Battery:** daily min/avg/max SoC band, daily cycle delta + cumulative cycles (`bat_cycles_max`), charge/discharge energy per day, daily equivalent full cycles if useful.
- **Grid:** daily import/export energy, daily peak import/export power (requires max power aggregates; add only if useful), self-consumption/sufficiency trends.
- **Heatpump:** thermal energy proxy from thermal-power sums; daily runtime hours (`SUM(active_samples) * 10 / 3600`), heating vs DHW vs defrost share from exact `mode_*_samples` counts; daily avg reported COP vs outside temp using an XY/scatter chart (label as average reported COP; electrical input power is not captured, so no energy-based COP); COP by outside-temp bins.
- **Temperatures:** daily min/avg/max bands (outside, flow/return, DHW/buffer, heating set/actual) for seasonal drift; seasonal frost/source temp views.
- **Run reason:** dominant mode/reason shares over time derived from 5m-bucketed mode/reason counts; prefer exact mode counts for heating/DHW/defrost; detailed `heatpump_info` reason shares can use 5m per-reason counts if added later (not long-bucket `mode()`).

### 5) Validation / rollout

1. Confirm TimescaleDB `extversion >= 2.7` and CAGG support. Apply `db/long-range.sql` with a privileged DB role statement-by-statement (not wrapped in a single transaction); confirm 6 CAGGs and 6 refresh jobs (`timescaledb_information.continuous_aggregates`, `timescaledb_information.jobs`), explicit `materialized_only=true`, and grants for the Grafana role.
2. One-time backfill refresh per CAGG (off-peak); spot-check weighted averages, conditional sums, and energy totals vs raw for a known day/week. Verify raw/CAGG rows match for full buckets and confirm missing tail is as expected.
3. `EXPLAIN ANALYZE` a representative 90d/1y panel query before/after (should hit CAGG/chunks, far fewer rows; verify inactive UNION branches are pruned).
4. Grafana: verify 24h / 2d / 7d / 30d / 90d / 1y / “all” for query time, point density, and value correctness (90d+ daily resolution expected; small missing tail at CAGG boundary expected/OK). Check variables exist and new dashboards (`overview`, `near-time`, `long-term`) replace the old two.
5. Confirm overview live panels still read raw latest values and have no time-picker dependency.
6. After deploy, watch daemon/DB logs for DB errors (app code unchanged for read-side CAGGs).

## Scope / non-goals

- In scope: `db/long-range.sql` (migration script) + three new Grafana dashboard JSONs (`overview`, `near-time`, `long-term`) replacing the two current dashboard files + README/docs updates as needed.
- Out of scope / explicitly not planned: no changes to observer `init` code; **no new DB indices** (existing hypertable time indexes suffice); no real-time CAGG mode; no raw-tail union; no compression/retention policy in this change; no daemon behavior changes; daily buckets remain UTC-aligned.
- Risk/assumptions: TimescaleDB >= 2.7 required for `mode()` ordered-set aggregate/FILTER in CAGG definitions; CAGG/policy creation/refresh needs DB privileges and compatible TimescaleDB version; energy math assumes the fixed 10s sample-and-hold polling interval; existing datasource UID handling and Grafana v2 dashboard JSON structure must be preserved in the three new dashboard files.
