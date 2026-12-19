# AGENTS.md

## Project

Guile Scheme 3.0 daemon that polls home devices (Kostal Plenticore PV inverter, IDM heatpump) and writes metrics to TimescaleDB.

## Commands

- `make install` — installs binary to `/usr/local/bin/home-observe`, modules to `/usr/local/share/guile/site/3.0/home-observe/`, and systemd service to `/etc/systemd/system/`
- `make uninstall` — reverses install
- Root `Makefile` delegates to `systemd/` and `home-observe/` subdirectories in that order

## Config

- Read from `/etc/home-observe.cfg` as a Scheme s-expression (alist with `"plenticore"` and `"idm"` keys)
- Each section contains: `"host"` (optional, defaults to `plenticore.fritz.box` / `idm.fritz.box`), `"password"`, and `"connection"` (dbi connection spec)
- `home-observe.cfg` is gitignored (contains secrets)

## Architecture

- `home-observe/main.scm` — entry point, spawns two threads with `run-observer` wrapper (top-level crash recovery with 5s restart)
- `home-observe/plenticore.scm` — SCRAM auth + AES-GCM session encryption, polls inverter API, writes to `plenticore` hypertable
- `home-observe/idm.scm` — WebSocket-based heatpump observer, writes to `idm` hypertable
- `home-observe/aes.scm` — AES-GCM encrypt/decrypt (libgcrypt C FFI via `system foreign`)
- `home-observe/util.scm` — `with-dbi-handle` and `log-error` helpers
- `grafana/overview.json` — live raw/latest-value dashboard (no time picker)
- `grafana/near-time.json` — detail dashboard; queries route raw/CAGG by range via constant variables (`raw_max_s`, `cagg_5m_max_s`, `cagg_1h_max_s`)
- `grafana/long-term.json` — seasonal dashboard over `*_1d` continuous aggregates (UTC)
- `db/init.sql` — authoritative base schema; `db/long-range.sql` — continuous aggregates, refresh policies, grants
- `systemd/home-observe.service` — runs `/usr/local/bin/home-observe`, restarts on failure

## Dependencies

Guile 3.0 modules: `dbi`, `gcrypt`, `json` (guile-json). `home-observe/aes.scm` provides AES-GCM via libgcrypt C FFI (`system foreign`). `aes.c` is a standalone test file, not used.

## Error handling

- Each observer has a two-tier retry strategy: internal retry with exponential backoff (5s → 120s cap) for transient errors, plus `run-observer` in `main.scm` for full restart
- Plenticore: `with-rfc5802-auth` has an outer `auth-loop` that restarts full SCRAM auth if the body exits (e.g. refresh fails). The inner `guard` covers the thunk and refresh attempt; if refresh throws, it propagates and triggers full re-auth
- IDM: WebSocket connect/poll failures caught by outer `catch #t`, reconnect with same backoff pattern

## Key gotchas

- Plenticore uses a custom SCRAM-based auth flow (not standard) with AES-GCM encrypted session tokens
- `iv_digi_in` is stored as `bit(4)` — cast with `::bit(4)` in SQL
- Plenticore sign convention: `bat_p > 0` = discharge, `bat_p < 0` = charge; `grid_p > 0` = feed-in/export, `grid_p < 0` = grid import. CAGG conditional columns in `db/long-range.sql` use the same meanings.
- Polling interval is hardcoded to 10 seconds in both observers
- IDM connects via `ws://` (unencrypted) on port `61220`; protocol is undocumented but used by Navigator web UI so likely complete
- IDM WebSocket fields `heatpump.performance.thermalPower` and `heatpump.performance.number` are now captured (was TODO in `idm.scm`)
- IDM `heatpump.performance.thermalPower` is in **kW** (not W). Long-term `Wärmeertrag` therefore integrates `sum(kW) × 10 s / 3600` to kWh. The upstream field was renamed and only captured since ~2026-12-18 21:00, so earlier rows are NULL and historical thermal energy totals are incomplete.
- The device can emit an all-zero sample on reconnect (`bat_soc`, `bat_cycles`, powers all 0). Long-term panels exclude zero when taking `MIN` (battery cycles, SoC min) so one glitch row doesn't report 0% or lifetime cycles. For the daily SoC band the positive min is kept in the CAGG (`bat_soc_min_pos`) so a day with a zero sample is not dropped from the band.
- Plenticore `home_p_pv`, `home_p_bat`, `home_p_grid` are always signed such that they sum exactly to `home_p`; `home_p_grid` can be negative during export.
- IDM heatpump demand reason ("why is it running", `RD_REQ_*`) is captured as raw `heatpump_info` (bitmask) + `heatpump_operation_mode` columns in `idm`; decode per mode 1/2/4 tables documented in `idm-websocket.md` (Grafana SQL) — `system.heatpump.info` is only present while the heatpump is running
- Modbus TCP (port 502) is the documented alternative: register maps exist for Navigator 2.0 (`812170_modbus-tcp_navigator-2-0.pdf`) and 10.0 (`812663_Rev.0`); must be enabled in heat pump under *Settings → Building Management → Modbus TCP: On*
- Both tables created on first run via `CREATE TABLE IF NOT EXISTS` with TimescaleDB hypertable extension
- No test suite exists
