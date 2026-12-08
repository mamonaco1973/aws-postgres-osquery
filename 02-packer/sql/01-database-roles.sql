-- =============================================================================
-- FILE: 01-database-roles.sql
-- =============================================================================
-- Database and roles. Run as the postgres superuser:
--   psql -v postgres_password=... -v osquery_reader_password=... -f this
-- Idempotent: every object is created only if missing, passwords are reset.
-- =============================================================================

\set ON_ERROR_STOP 1

-- -----------------------------------------------------------------------------
-- Database
-- -----------------------------------------------------------------------------
SELECT 'CREATE DATABASE osquerydb'
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'osquerydb')
\gexec

-- -----------------------------------------------------------------------------
-- Roles
-- -----------------------------------------------------------------------------
-- postgres        superuser: installs the extension, owns the foreign server
--                 and tables, and is the only role that may call
--                 osquery_query() (arbitrary osquery SQL).
-- osquery_reader  what pgweb users sign in as: SELECT on the imported
--                 tables minus the ones that reach out of the host (see
--                 02-osquery-fdw.sql), nothing else.
-- -----------------------------------------------------------------------------
SELECT 'CREATE ROLE osquery_reader LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'osquery_reader')
\gexec

SELECT format('ALTER ROLE postgres PASSWORD %L', :'postgres_password') \gexec
SELECT format('ALTER ROLE osquery_reader PASSWORD %L', :'osquery_reader_password')
\gexec

-- A nested-loop join runs one osquery query per outer row; cap a runaway
-- one from pgweb. Cancelling works mid-call (the FDW polls for interrupts).
ALTER ROLE osquery_reader SET statement_timeout = '2min';

REVOKE ALL ON DATABASE osquerydb FROM PUBLIC;
GRANT CONNECT ON DATABASE osquerydb TO osquery_reader;

\connect osquerydb
REVOKE ALL ON SCHEMA public FROM PUBLIC;
