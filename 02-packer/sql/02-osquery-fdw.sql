-- =============================================================================
-- FILE: 02-osquery-fdw.sql
-- =============================================================================
-- The extension, its server and the osquery schema: one foreign table per
-- osquery table, imported from the running osqueryd. Run as postgres after
-- the extension is installed. Re-running rebuilds the schema, which picks
-- up tables a newer osquery adds.
-- =============================================================================

\set ON_ERROR_STOP 1
\connect osquerydb

CREATE EXTENSION IF NOT EXISTS osquery_fdw;

-- -----------------------------------------------------------------------------
-- Server
-- -----------------------------------------------------------------------------
-- The socket is the systemd relay (osquery-fdw.socket, group osquery-fdw),
-- not osqueryd's own root-only /var/osquery/osquery.em.
-- -----------------------------------------------------------------------------
CREATE SERVER IF NOT EXISTS osquery FOREIGN DATA WRAPPER osquery_fdw
  OPTIONS (socket '/run/osquery-fdw/osquery.em', timeout '30');

-- -----------------------------------------------------------------------------
-- Schema
-- -----------------------------------------------------------------------------
DROP SCHEMA IF EXISTS osquery CASCADE;
CREATE SCHEMA osquery;
COMMENT ON SCHEMA osquery IS
  'Live osquery tables (osquery_fdw). Every query runs osquery now.';

IMPORT FOREIGN SCHEMA osquery FROM SERVER osquery INTO osquery;

SELECT count(*) AS imported_tables
FROM pg_foreign_table ft
JOIN pg_class c ON c.oid = ft.ftrelid
WHERE c.relnamespace = 'osquery'::regnamespace;

-- -----------------------------------------------------------------------------
-- Grants
-- -----------------------------------------------------------------------------
-- Reading any of these tables shows root's view of the host, so the grant
-- is the security boundary. Held back from osquery_reader:
--   curl, curl_certificate  make the host open outbound connections
--                           (requests from inside the VPC)
--   carves                  can start a file carve
-- -----------------------------------------------------------------------------
GRANT USAGE ON SCHEMA osquery TO osquery_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA osquery TO osquery_reader;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['curl', 'curl_certificate', 'carves'] LOOP
    IF to_regclass(format('osquery.%I', t)) IS NOT NULL THEN
      EXECUTE format('REVOKE SELECT ON osquery.%I FROM osquery_reader', t);
    END IF;
  END LOOP;
END $$;
