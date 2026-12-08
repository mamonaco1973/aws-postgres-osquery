-- =============================================================================
-- FILE: queries.sql   ("Try it" walkthrough; run as osquery_reader)
-- =============================================================================
-- Paste into pgweb's Query tab one at a time, or run them all:
--   psql -h localhost -U osquery_reader -d osquerydb -f queries.sql
-- Every query asks osqueryd for live data; nothing is cached or stored.
-- =============================================================================

-- 1. What is this machine?
SELECT o.name, o.version, k.version AS kernel, s.cpu_brand, s.physical_memory
FROM osquery.os_version o, osquery.kernel_info k, osquery.system_info s;

-- 2. The ten processes using the most memory.
SELECT pid, name, uid, pg_size_pretty(resident_size) AS rss, cmdline
FROM osquery.processes
ORDER BY resident_size DESC NULLS LAST
LIMIT 10;

-- 3. Who listens on which port: a join of two osquery tables, done by
--    PostgreSQL (osquery returns both tables; the join is local).
SELECT l.address, l.port, l.protocol, p.name, p.pid
FROM osquery.listening_ports l
JOIN osquery.processes p USING (pid)
WHERE l.port <> 0
ORDER BY l.port;

-- 4. Accounts that can log in.
SELECT username, uid, shell, directory
FROM osquery.users
WHERE shell NOT LIKE '%nologin' AND shell NOT LIKE '%false'
ORDER BY uid;

-- 5. Filter pushdown: EXPLAIN shows the SQL osquery receives.
--    osquery's LIKE ignores case, so PostgreSQL rechecks every row
--    ("Filter:") and the answer is still case-sensitive.
EXPLAIN (VERBOSE, COSTS OFF)
SELECT name, version FROM osquery.deb_packages WHERE name LIKE 'openssl%';

SELECT name, version, arch FROM osquery.deb_packages WHERE name LIKE 'openssl%';

-- 6. Tables with a REQUIRED column (file, hash, ...) need it in the WHERE
--    clause, and pushdown delivers it to osquery.
SELECT path, mode, uid, size, to_timestamp(mtime) AS modified
FROM osquery.file
WHERE path LIKE '/etc/ssh/%'
ORDER BY path;

-- 7. ... or a join supplies it. Here the planner picks a nested loop: one
--    hash lookup per running binary, path filled in from the outer row
--    (EXPLAIN shows "WHERE path = $1").
EXPLAIN (VERBOSE, COSTS OFF)
SELECT p.name, h.sha256
FROM osquery.processes p JOIN osquery.hash h ON h.path = p.path;

SELECT DISTINCT p.name, p.path, left(h.sha256, 16) AS sha256_prefix
FROM osquery.processes p
JOIN osquery.hash h ON h.path = p.path
ORDER BY p.name;

-- 8. Mix osquery with PostgreSQL's own catalog: every database session
--    next to what the OS says about its server process.
SELECT a.pid, a.usename, a.application_name, a.state,
       pg_size_pretty(p.resident_size) AS rss,
       p.user_time + p.system_time AS cpu_ms
FROM pg_stat_activity a
JOIN osquery.processes p ON p.pid = a.pid
ORDER BY a.pid;

-- 9. Without its required column, osquery refuses the scan and says so:
--    ERROR: ... Table file was queried without a required column ...
SELECT count(*) FROM osquery.file;
