#!/bin/bash
# ==============================================================================
# FILE: configure_server.sh   (baked into the AMI as /opt/pgosquery/)
# ==============================================================================
# The boot-time half of the lab, run by 03-server's user data. Everything
# that doesn't need a password is already in the AMI (build_ami.sh); this
# only does what does need one:
#   1) wait for osqueryd and PostgreSQL
#   2) database, roles, extension, schema import, browse views (sql/01-03)
#   3) smoke test as osquery_reader
#   4) /root/bootstrap.done
#
# Expects POSTGRES_PASSWORD and OSQUERY_READER_PASSWORD in the environment.
# Idempotent: the SQL is safe to repeat; the schema is dropped and
# re-imported on every run.
# ==============================================================================

set -euo pipefail

LAB=/opt/pgosquery

: "${POSTGRES_PASSWORD:?}" "${OSQUERY_READER_PASSWORD:?}"

# ==============================================================================
# 1) Wait for the services
# ==============================================================================
# The import asks the running osqueryd for its table list, so its socket
# must exist before 02-osquery-fdw.sql runs.
# ==============================================================================
systemctl start osqueryd postgresql
for _ in $(seq 1 60); do
  [ -S /var/osquery/osquery.em ] && break
  sleep 1
done
[ -S /var/osquery/osquery.em ] || { echo "ERROR: osqueryd socket missing"; exit 1; }

for _ in $(seq 1 30); do
  runuser -u postgres -- pg_isready -q && break
  sleep 1
done

# ==============================================================================
# 2) Database, roles, extension, schema
# ==============================================================================
{
  echo "NOTE: $(date -u) building osquerydb"
  for f in 01-database-roles 02-osquery-fdw 03-browse-views; do
    echo "NOTE: $f.sql"
    # Run from /tmp: postgres can't read root's working directory.
    (cd /tmp && runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 \
       -v postgres_password="$POSTGRES_PASSWORD" \
       -v osquery_reader_password="$OSQUERY_READER_PASSWORD" \
       -f "$LAB/sql/$f.sql")
  done
} >> /root/db_setup.log 2>&1

# ==============================================================================
# 3) Smoke test
# ==============================================================================
# The same path a pgweb user takes: TCP login as osquery_reader, through
# the extension, the relay and osqueryd. A failure stops the bootstrap
# before the marker, so validate.sh reports it.
# ==============================================================================
PGPASSWORD="$OSQUERY_READER_PASSWORD" psql -X -v ON_ERROR_STOP=1 \
  -h localhost -U osquery_reader -d osquerydb >> /root/smoke.log 2>&1 <<'SQL'
SELECT count(*) AS foreign_tables FROM information_schema.foreign_tables
 WHERE foreign_table_schema = 'osquery';
SELECT name, version FROM osquery.os_version;
SELECT count(*) AS processes FROM osquery.processes;
SELECT path, size FROM osquery.file WHERE path = '/etc/hostname';
SELECT count(*) AS hashed FROM osquery.processes p
  JOIN osquery.hash h ON h.path = p.path;
SQL

systemctl status pgweb --no-pager >> /root/pgweb.log 2>&1 || true

# ==============================================================================
# 4) Done
# ==============================================================================
touch /root/bootstrap.done
echo "NOTE: $(date -u) bootstrap complete"
