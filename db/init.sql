-- ============================================================================
-- db/init.sql
--
-- Authoritative schema setup for the home-observe TimescaleDB.
--
-- This is the same DDL the observers run on startup in their `init` functions
-- (home-observe/plenticore.scm and home-observe/idm.scm); kept here as a
-- standalone, idempotent script for manual / fresh-database provisioning.
-- Continuous aggregates and refresh policies for long-range queries live in
-- db/long-range.sql and are applied separately.
--
-- Requirements: PostgreSQL with the TimescaleDB extension available.
-- Apply with a privileged role, statement-by-statement (do not wrap in a
-- single transaction):
--
--   psql -h HOST -U ROLE -d DBNAME -f db/init.sql
--
-- Idempotent: safe to re-run. Existing tables are left untouched except for
-- the additive ALTER TABLE ... ADD COLUMN IF NOT EXISTS statements.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS timescaledb;

-- ----------------------------------------------------------------------------
-- Plenticore (Kostal PV inverter) samples, polled every 10 seconds.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS plenticore (
  time        TIMESTAMPTZ NOT NULL,

  home_p double precision not null,
  home_p_pv double precision not null,
  home_p_bat double precision not null,
  home_p_grid double precision not null,

  iv_state smallint not null,
  iv_limit double precision not null,
  iv_em_state smallint not null,
  iv_digi_in bit(4) not null,
  iv_p double precision not null,
  iv_freq double precision not null,
  iv_cosphi double precision not null,
  iv_l1_u double precision not null,
  iv_l1_i double precision not null,
  iv_l1_p double precision not null,
  iv_l2_u double precision not null,
  iv_l2_i double precision not null,
  iv_l2_p double precision not null,
  iv_l3_u double precision not null,
  iv_l3_i double precision not null,
  iv_l3_p double precision not null,

  pv1_u double precision not null,
  pv1_i double precision not null,
  pv1_p double precision not null,

  pv2_u double precision not null,
  pv2_i double precision not null,
  pv2_p double precision not null,

  bat_u double precision not null,
  bat_i double precision not null,
  bat_p double precision not null,
  bat_soc smallint not null,
  bat_cycles integer not null,

  grid_p double precision not null
) WITH (timescaledb.hypertable);

-- ----------------------------------------------------------------------------
-- IDM (heat pump) samples, polled every 10 seconds.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS idm (
  time        TIMESTAMPTZ NOT NULL,

  heatpump_active boolean not null,
  heatpump_flow double precision not null,
  heatpump_return double precision not null,
  heatpump_source double precision not null,
  heatpump_thermal_power double precision,
  heatpump_perf_number double precision,

  heating_active boolean not null,
  heating_set double precision not null,
  heating_actual double precision not null,

  circulation_active boolean not null,
  freshwater_top double precision not null,
  freshwater_bottom double precision not null,

  buffer double precision not null,
  outside double precision not null,

  heatpump_info integer,
  heatpump_operation_mode integer
) WITH (timescaledb.hypertable);

-- ----------------------------------------------------------------------------
-- Additive schema evolution for existing databases:
-- CREATE TABLE IF NOT EXISTS does not add columns to an existing table.
-- ----------------------------------------------------------------------------
ALTER TABLE idm ADD COLUMN IF NOT EXISTS heatpump_info integer;
ALTER TABLE idm ADD COLUMN IF NOT EXISTS heatpump_operation_mode integer;
