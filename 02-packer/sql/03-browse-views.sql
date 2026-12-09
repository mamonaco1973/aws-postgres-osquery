-- =============================================================================
-- FILE: 03-browse-views.sql
-- =============================================================================
-- One plain view per osquery foreign table, in schema osquery_views, so
-- pgweb's sidebar has something to show: its object browser lists tables,
-- views, materialized views, functions and sequences, but not foreign
-- tables. Run as postgres after 02-osquery-fdw.sql (whose DROP SCHEMA
-- osquery CASCADE removes these views, so this rebuilds them every time).
--
-- A simple view is inlined before planning, so filters and joins on a view
-- are pushed to osquery exactly as on the foreign table.
--
-- Left out:
--   tables with a 'required' option (file, hash, magic, ...): clicking one
--     in pgweb runs it with no WHERE clause, which osquery always refuses
--   tables osquery_reader can't read (curl, curl_certificate, carves)
--
-- security_invoker: the view checks the caller's privileges on the foreign
-- table, not postgres's, so a view can never widen what osquery_reader
-- sees.
-- =============================================================================

\set ON_ERROR_STOP 1
\connect osquerydb

DROP SCHEMA IF EXISTS osquery_views CASCADE;
CREATE SCHEMA osquery_views;
COMMENT ON SCHEMA osquery_views IS
  'Browsable views over the osquery foreign tables (for pgweb''s sidebar).';

DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT c.relname
    FROM pg_foreign_table ft
    JOIN pg_class c ON c.oid = ft.ftrelid
    WHERE c.relnamespace = 'osquery'::regnamespace
      AND NOT EXISTS (SELECT 1 FROM unnest(ft.ftoptions) o
                      WHERE o LIKE 'required=%')
      AND has_table_privilege('osquery_reader', c.oid, 'SELECT')
    ORDER BY c.relname
  LOOP
    EXECUTE format(
      'CREATE VIEW osquery_views.%I WITH (security_invoker = true) AS '
      'SELECT * FROM osquery.%I', r.relname, r.relname);
  END LOOP;
END $$;

GRANT USAGE ON SCHEMA osquery_views TO osquery_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA osquery_views TO osquery_reader;

SELECT count(*) AS browse_views
FROM pg_views WHERE schemaname = 'osquery_views';
