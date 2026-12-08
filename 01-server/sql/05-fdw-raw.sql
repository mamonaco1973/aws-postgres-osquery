-- =============================================================================
-- FILE: 05-fdw-raw.sql
-- =============================================================================
-- Raw audit records next to ausearch's events, both virtual, so the two can
-- be compared. No ausearch here: the raw wrapper reads the log lines itself.
--   audit_fdw.raw_csv      one row per log line (foreign table, not granted)
--   audit_fdw.raw_records  same, with a timestamptz: what audit_reader reads
--   audit_fdw.raw_events   SYSCALL + CWD + PATH records grouped per event,
--                          classified into an operation
-- Joins with audit_fdw.events on (event_time, serial). Serial alone is not
-- unique: auditd's own DAEMON_* events have a separate counter.
-- Idempotent: dropping the foreign table drops both views.
-- =============================================================================

\set ON_ERROR_STOP 1
\connect auditdb

-- -----------------------------------------------------------------------------
-- raw_csv: raw-split.awk already did the parsing (fields as JSON objects),
-- so the columns can be typed here: a bad value fails the query visibly.
-- delimiter 0x02 and quote 0x01 never occur in the output, so quotes and
-- backslashes in a line pass through as written.
-- -----------------------------------------------------------------------------
DROP FOREIGN TABLE IF EXISTS audit_fdw.raw_csv CASCADE;
CREATE FOREIGN TABLE audit_fdw.raw_csv (
  source_file text, line_no bigint, record_type text, event_epoch text,
  serial bigint, fields jsonb, enriched jsonb, line text)
  SERVER audit_files
  OPTIONS (program '/usr/local/lib/audit-fdw/raw /var/log/audit',
           format 'csv', delimiter E'\x02', quote E'\x01');

-- -----------------------------------------------------------------------------
-- raw_records: one row per log line.
--   fields    key=value pairs before 0x1d, values exactly as written
--             (quotes kept, hex left encoded)
--   enriched  the ENRICHED pairs after 0x1d (NULL if the line has none)
-- The epoch is "SEC.MSS"; built without floating point so it matches
-- audit_fdw.events to the millisecond.
-- -----------------------------------------------------------------------------
CREATE VIEW audit_fdw.raw_records AS
  SELECT source_file, line_no, record_type,
         to_timestamp(split_part(event_epoch, '.', 1)::bigint)
           + split_part(event_epoch, '.', 2)::int * interval '1 millisecond'
           AS event_time,
         serial, fields, enriched, line
  FROM audit_fdw.raw_csv;

-- -----------------------------------------------------------------------------
-- Helpers
-- -----------------------------------------------------------------------------

-- hex_to_bigint: syscall arguments (a0-a3) are unpadded hex.
CREATE OR REPLACE FUNCTION audit_fdw.hex_to_bigint(v text)
RETURNS bigint
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
AS $$ SELECT ('x' || lpad(v, 16, '0'))::bit(64)::bigint $$;

-- decode_value: a string field as auditd wrote it ->  its text.
--   "text"   quoted: printable, no spaces or quotes  -> text
--   2F646174 unquoted hex: anything else             -> decoded
--   (null)                                           -> NULL
-- Decoded bytes that are not valid UTF-8 become \xNN (bytes >= 0x80 and
-- control characters), the form ausearch and utf8-clean use.
CREATE OR REPLACE FUNCTION audit_fdw.decode_value(v text)
RETURNS text
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
AS $$
DECLARE
  b bytea;
  out text := '';
  i int;
  c int;
BEGIN
  IF v = '(null)' THEN
    RETURN NULL;
  ELSIF length(v) >= 2 AND left(v, 1) = '"' AND right(v, 1) = '"' THEN
    RETURN substr(v, 2, length(v) - 2);
  ELSIF v !~ '^([0-9A-F]{2})+$' THEN
    RETURN v;
  END IF;
  b := decode(v, 'hex');
  -- The exception block is entered only for hex values (rare).
  BEGIN
    IF position('\x00'::bytea IN b) = 0 THEN
      RETURN convert_from(b, 'UTF8');
    END IF;
  EXCEPTION WHEN character_not_in_repertoire OR untranslatable_character THEN
    NULL;  -- fall through to the escaped form
  END;
  FOR i IN 0 .. length(b) - 1 LOOP
    c := get_byte(b, i);
    out := out || CASE WHEN c BETWEEN 32 AND 126 THEN chr(c)
                       ELSE '\x' || lpad(to_hex(c), 2, '0') END;
  END LOOP;
  RETURN out;
END
$$;

-- join_cwd: a relative name joined to the process's CWD.
CREATE OR REPLACE FUNCTION audit_fdw.join_cwd(cwd text, name text)
RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$
  SELECT CASE
           WHEN name IS NULL THEN NULL
           WHEN left(name, 1) = '/' OR cwd IS NULL THEN name
           WHEN right(cwd, 1) = '/' THEN cwd || name
           ELSE cwd || '/' || name
         END
$$;

-- open_flags: open/openat flags (x86_64 values) as text, for comparisons.
-- open(path, flags, mode) has them in a1; openat(dirfd, path, flags, mode)
-- in a2. NULL for any other syscall.
CREATE OR REPLACE FUNCTION audit_fdw.open_flags(syscall text, a1 text,
                                                a2 text)
RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$
  WITH f(v) AS (
    SELECT CASE syscall
             WHEN 'open'   THEN audit_fdw.hex_to_bigint(a1)
             WHEN 'openat' THEN audit_fdw.hex_to_bigint(a2)
           END)
  SELECT concat_ws('|',
           CASE v & 3 WHEN 0 THEN 'O_RDONLY' WHEN 1 THEN 'O_WRONLY'
                      WHEN 2 THEN 'O_RDWR' ELSE 'O_ACCMODE' END,
           CASE WHEN v & x'40'::int     <> 0 THEN 'O_CREAT' END,
           CASE WHEN v & x'80'::int     <> 0 THEN 'O_EXCL' END,
           CASE WHEN v & x'100'::int    <> 0 THEN 'O_NOCTTY' END,
           CASE WHEN v & x'200'::int    <> 0 THEN 'O_TRUNC' END,
           CASE WHEN v & x'400'::int    <> 0 THEN 'O_APPEND' END,
           CASE WHEN v & x'800'::int    <> 0 THEN 'O_NONBLOCK' END,
           CASE WHEN v & x'10000'::int  <> 0 THEN 'O_DIRECTORY' END,
           CASE WHEN v & x'20000'::int  <> 0 THEN 'O_NOFOLLOW' END,
           CASE WHEN v & x'80000'::int  <> 0 THEN 'O_CLOEXEC' END,
           CASE WHEN v & x'200000'::int <> 0 THEN 'O_PATH' END,
           CASE WHEN v & x'400000'::int <> 0 THEN 'O_TMPFILE' END)
  FROM f
  WHERE v IS NOT NULL
$$;

-- -----------------------------------------------------------------------------
-- raw_events: one row per event that has SYSCALL, CWD or PATH records,
-- grouped by (event_time, serial) across files. Only these are kept:
--   SYSCALL  syscall, a0-a3, success, exit, items, uid, auid, exe, key
--   CWD      cwd
--   PATH     paths: [{name, nametype, inode, dev, mode}] in item order
-- Strings are decoded (quotes removed, hex decoded). syscall is the
-- ENRICHED name (SYSCALL=openat), falling back to an x86_64 table, then to
-- the number.
--   complete     there is a SYSCALL record and PATH count = items
--   operation    successful, complete events only, first rule that matches:
--     READ    open/openat, read-only, exactly one PATH and it is NORMAL
--     RENAME  rename/renameat2, both PARENT items have the same inode
--     MOVE    rename/renameat2, different PARENT inodes
--     CREATE  mkdir/mkdirat, or open/openat with O_CREAT, without O_APPEND
--     DELETE  unlink/unlinkat/rmdir
--     UPDATE  utimensat
--   skip_reason  why operation is NULL
--   op_path      READ/CREATE/DELETE/UPDATE: the first non-PARENT item;
--                RENAME/MOVE: the first DELETE item (the old name)
--   op_new_path  RENAME/MOVE: the first CREATE item (the new name)
-- Relative names are joined to the CWD, as the operation rules do (even for
-- the *at syscalls, whose dirfd may be another directory).
-- -----------------------------------------------------------------------------
CREATE VIEW audit_fdw.raw_events AS
WITH grouped AS (
  SELECT r.event_time, r.serial,
         (array_agg(r.fields) FILTER (WHERE r.record_type = 'SYSCALL'))[1]
           AS sc,
         (array_agg(r.enriched) FILTER (WHERE r.record_type = 'SYSCALL'))[1]
           AS sc_enr,
         (array_agg(r.fields ->> 'cwd')
            FILTER (WHERE r.record_type = 'CWD'))[1] AS cwd_raw,
         coalesce(jsonb_agg(jsonb_build_object(
                    'name',     audit_fdw.decode_value(r.fields ->> 'name'),
                    'nametype', r.fields ->> 'nametype',
                    'inode',    (r.fields ->> 'inode')::numeric,
                    'dev',      r.fields ->> 'dev',
                    'mode',     r.fields ->> 'mode')
                  ORDER BY (r.fields ->> 'item')::int)
                    FILTER (WHERE r.record_type = 'PATH'),
                  '[]') AS paths,
         count(*) FILTER (WHERE r.record_type = 'PATH') AS path_count
  FROM audit_fdw.raw_records AS r
  WHERE r.record_type IN ('SYSCALL', 'CWD', 'PATH')
  GROUP BY r.event_time, r.serial
),
base AS (
  SELECT g.event_time, g.serial,
         coalesce(
           btrim(g.sc_enr ->> 'SYSCALL', '"'),
           CASE WHEN g.sc ->> 'arch' = 'c000003e' THEN
             CASE g.sc ->> 'syscall'
               WHEN '2'   THEN 'open'     WHEN '257' THEN 'openat'
               WHEN '82'  THEN 'rename'   WHEN '264' THEN 'renameat'
               WHEN '316' THEN 'renameat2'
               WHEN '83'  THEN 'mkdir'    WHEN '258' THEN 'mkdirat'
               WHEN '87'  THEN 'unlink'   WHEN '263' THEN 'unlinkat'
               WHEN '84'  THEN 'rmdir'    WHEN '280' THEN 'utimensat'
             END
           END,
           g.sc ->> 'syscall') AS syscall,
         g.sc ->> 'a0' AS a0, g.sc ->> 'a1' AS a1,
         g.sc ->> 'a2' AS a2, g.sc ->> 'a3' AS a3,
         (g.sc ->> 'success') = 'yes' AS success,
         (g.sc ->> 'exit')::bigint AS exit,
         (g.sc ->> 'items')::int AS items,
         (g.sc ->> 'uid')::bigint AS uid,
         (g.sc ->> 'auid')::bigint AS auid,
         audit_fdw.decode_value(g.sc ->> 'exe') AS exe,
         audit_fdw.decode_value(g.sc ->> 'key') AS key,
         audit_fdw.decode_value(g.cwd_raw) AS cwd,
         g.paths, g.path_count,
         coalesce(g.sc IS NOT NULL
                  AND g.path_count = (g.sc ->> 'items')::int, false)
           AS complete
  FROM grouped AS g
),
facts AS (
  SELECT b.*,
         CASE b.syscall
           WHEN 'open'   THEN audit_fdw.hex_to_bigint(b.a1)
           WHEN 'openat' THEN audit_fdw.hex_to_bigint(b.a2)
         END AS oflags,
         (SELECT array_agg(p ->> 'nametype')
          FROM jsonb_array_elements(b.paths) p) AS nametypes,
         (SELECT array_agg(p ->> 'inode') FROM jsonb_array_elements(b.paths) p
          WHERE p ->> 'nametype' = 'PARENT') AS parent_inodes
  FROM base AS b
),
classified AS (
  SELECT f.*,
         CASE
           WHEN NOT f.complete OR NOT f.success THEN NULL
           WHEN f.syscall IN ('open', 'openat') AND f.oflags & 3 = 0
                AND f.nametypes = ARRAY['NORMAL'] THEN 'READ'
           WHEN f.syscall IN ('rename', 'renameat2') THEN
             CASE WHEN cardinality(f.parent_inodes) = 2
                       AND f.parent_inodes[1] = f.parent_inodes[2]
                  THEN 'RENAME' ELSE 'MOVE' END
           WHEN f.syscall IN ('mkdir', 'mkdirat') THEN 'CREATE'
           WHEN f.syscall IN ('open', 'openat')
                AND f.oflags & x'40'::int <> 0
                AND f.oflags & x'400'::int = 0 THEN 'CREATE'
           WHEN f.syscall IN ('unlink', 'unlinkat', 'rmdir') THEN 'DELETE'
           WHEN f.syscall = 'utimensat' THEN 'UPDATE'
         END AS operation
  FROM facts AS f
)
SELECT c.event_time, c.serial, c.syscall, c.a0, c.a1, c.a2, c.a3,
       c.success, c.exit, c.items, c.uid, c.auid, c.exe, c.key, c.cwd,
       c.paths, c.complete, c.operation,
       CASE
         WHEN c.operation IS NOT NULL THEN NULL
         WHEN c.syscall IS NULL THEN 'no SYSCALL record'
         WHEN NOT c.complete THEN
           format('incomplete: %s of %s PATH records', c.path_count, c.items)
         WHEN NOT c.success THEN format('failed: exit %s', c.exit)
         WHEN c.syscall IN ('open', 'openat') THEN
           CASE
             WHEN c.oflags & 3 = 0 AND c.oflags & x'40'::int = 0 THEN
               format('read-only open with PATH items %s',
                      array_to_string(c.nametypes, ','))
             WHEN c.oflags & x'400'::int <> 0 THEN 'open with O_APPEND'
             ELSE 'write open without O_CREAT'
           END
         ELSE 'syscall not handled: ' || c.syscall
       END AS skip_reason,
       CASE WHEN c.operation IS NOT NULL THEN
         audit_fdw.join_cwd(c.cwd,
           (SELECT p.value ->> 'name'
            FROM jsonb_array_elements(c.paths) WITH ORDINALITY AS p
            WHERE CASE WHEN c.operation IN ('RENAME', 'MOVE')
                       THEN p.value ->> 'nametype' = 'DELETE'
                       ELSE p.value ->> 'nametype' IS DISTINCT FROM 'PARENT'
                  END
            ORDER BY p.ordinality LIMIT 1))
       END AS op_path,
       CASE WHEN c.operation IN ('RENAME', 'MOVE') THEN
         audit_fdw.join_cwd(c.cwd,
           (SELECT p.value ->> 'name'
            FROM jsonb_array_elements(c.paths) WITH ORDINALITY AS p
            WHERE p.value ->> 'nametype' = 'CREATE'
            ORDER BY p.ordinality LIMIT 1))
       END AS op_new_path
FROM classified AS c;

-- -----------------------------------------------------------------------------
-- Grants. raw_csv stays ungranted: the views read it with their owner's
-- privileges. Callers still need EXECUTE on the functions the views call.
-- -----------------------------------------------------------------------------
GRANT SELECT ON audit_fdw.raw_records, audit_fdw.raw_events TO audit_reader;
GRANT EXECUTE ON FUNCTION
  audit_fdw.hex_to_bigint(text),
  audit_fdw.decode_value(text),
  audit_fdw.join_cwd(text, text),
  audit_fdw.open_flags(text, text, text)
  TO audit_reader;
