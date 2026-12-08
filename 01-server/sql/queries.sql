-- =============================================================================
-- FILE: queries.sql   ("Try it"; also in README.md)
-- =============================================================================
-- Each query is written twice, identical except for the table:
--   audit_fdw.events     virtual: rebuilt from the log files on every query
--   audit_native.events  real: loaded every 60 s, indexed
-- Run them as audit_reader in pgweb and compare the results and the query
-- time pgweb shows. The real table can be up to 60 s behind, so right after
-- new activity its numbers may briefly trail the virtual table's.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. How many changes were made under /data
-- -----------------------------------------------------------------------------
SELECT count(*) FROM audit_fdw.events    WHERE key = 'data_watch';

SELECT count(*) FROM audit_native.events WHERE key = 'data_watch';


-- -----------------------------------------------------------------------------
-- 2. Who did what: an aggregation
-- -----------------------------------------------------------------------------
SELECT who, action, result, count(*)
FROM audit_fdw.events
WHERE key = 'data_watch'
GROUP BY who, action, result
ORDER BY who, count(*) DESC;

SELECT who, action, result, count(*)
FROM audit_native.events
WHERE key = 'data_watch'
GROUP BY who, action, result
ORDER BY who, count(*) DESC;


-- -----------------------------------------------------------------------------
-- 3. The ten most recent changes. new_value is a rename target, or the new
--    mode/owner for chmod/chown.
-- -----------------------------------------------------------------------------
SELECT event_time, who, action, result, file, new_value
FROM audit_fdw.events
WHERE key = 'data_watch'
ORDER BY event_time DESC
LIMIT 10;

SELECT event_time, who, action, result, file, new_value
FROM audit_native.events
WHERE key = 'data_watch'
ORDER BY event_time DESC
LIMIT 10;


-- -----------------------------------------------------------------------------
-- 4. Who deleted which file: the question the lab starts from. Rerun it
--    right after generate_events.sh to see the real table lag by up to 60 s.
-- -----------------------------------------------------------------------------
SELECT event_time, who, action, file
FROM audit_fdw.events
WHERE key = 'data_watch' AND action LIKE 'delete%'
ORDER BY event_time DESC;

SELECT event_time, who, action, file
FROM audit_native.events
WHERE key = 'data_watch' AND action LIKE 'delete%'
ORDER BY event_time DESC;


-- =============================================================================
-- Raw records vs ausearch (05-fdw-raw.sql)
-- =============================================================================
-- audit_fdw.raw_records  one row per log line, no ausearch
-- audit_fdw.raw_events   SYSCALL/CWD/PATH grouped per event, with the
--                        operation the rules derive (READ, CREATE, UPDATE,
--                        DELETE, RENAME, MOVE) or a skip_reason
-- Both are virtual, like audit_fdw.events: every query reads every file.
-- An event joins on (event_time, serial).
-- -----------------------------------------------------------------------------


-- -----------------------------------------------------------------------------
-- 5. Row counts: log lines, syscall events, ausearch events
-- -----------------------------------------------------------------------------
SELECT 'audit_fdw.raw_records' AS view, count(*) FROM audit_fdw.raw_records
UNION ALL
SELECT 'audit_fdw.raw_events', count(*) FROM audit_fdw.raw_events
UNION ALL
SELECT 'audit_fdw.events', count(*) FROM audit_fdw.events;


-- -----------------------------------------------------------------------------
-- 6. ausearch's action beside the syscall, its open flags and the derived
--    operation, latest first
-- -----------------------------------------------------------------------------
SELECT e.event_time, e.serial, e.action, e.result, r.syscall,
       audit_fdw.open_flags(r.syscall, r.a1, r.a2) AS open_flags,
       r.operation, r.skip_reason, e.file, r.op_path, e.new_value,
       r.op_new_path
FROM audit_fdw.events AS e
JOIN audit_fdw.raw_events AS r USING (event_time, serial)
WHERE e.key = 'data_watch'
ORDER BY e.event_time DESC, e.serial DESC
LIMIT 50;


-- -----------------------------------------------------------------------------
-- 7. The same mapping, summarized
-- -----------------------------------------------------------------------------
SELECT e.action, r.syscall,
       audit_fdw.open_flags(r.syscall, r.a1, r.a2) AS open_flags,
       r.operation, r.skip_reason, count(*)
FROM audit_fdw.events AS e
JOIN audit_fdw.raw_events AS r USING (event_time, serial)
WHERE e.key = 'data_watch'
GROUP BY 1, 2, 3, 4, 5
ORDER BY 1, 2, 3, 4, 5;


-- -----------------------------------------------------------------------------
-- 8. The raw lines behind the latest rename, as auditd wrote them
-- -----------------------------------------------------------------------------
SELECT r.source_file, r.line_no, r.record_type, r.line
FROM audit_fdw.raw_records AS r
LEFT JOIN audit_fdw.list_log_files() AS f ON f.name = r.source_file
JOIN (SELECT event_time, serial
      FROM audit_fdw.raw_events
      WHERE syscall IN ('rename', 'renameat', 'renameat2')
      ORDER BY event_time DESC, serial DESC
      LIMIT 1) AS last USING (event_time, serial)
ORDER BY f.file_order, r.line_no;  -- an event can span two files
