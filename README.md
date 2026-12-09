# Postgres + osquery: Query the Operating System With SQL

**osquery** exposes a Linux host as about 170 SQL tables: processes,
users, listening ports, installed packages, files, hashes, kernel modules.
But it is its own SQL engine. You can't join its tables to your own data,
grant access to them with database roles, or reach them from a normal
database client.

This lab adds a **PostgreSQL 18 extension, `osquery_fdw`**, written in Rust
with [pgrx](https://github.com/pgcentralfoundation/pgrx). One command turns
every osquery table into a PostgreSQL foreign table:

```sql
CREATE EXTENSION osquery_fdw;
CREATE SERVER osquery FOREIGN DATA WRAPPER osquery_fdw
  OPTIONS (socket '/run/osquery-fdw/osquery.em');
CREATE SCHEMA osquery;
IMPORT FOREIGN SCHEMA osquery FROM SERVER osquery INTO osquery;
```

From then on, plain SQL in any PostgreSQL client asks the live operating
system:

```sql
-- every running binary and its SHA-256
SELECT p.pid, p.name, h.sha256
FROM osquery.processes p
JOIN osquery.hash h ON h.path = p.path;

-- every database session next to what the OS says about its process
SELECT a.pid, a.usename, a.state, p.resident_size
FROM pg_stat_activity a
JOIN osquery.processes p ON p.pid = a.pid;
```

Nothing is copied or cached. Each query sends a request to `osqueryd` on
the same host and returns what it sees at that moment. A **pgweb** server
gives you a browser client.

<!-- TODO: pgweb.png screenshot from a deployed lab -->

## Architecture

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="architecture-dark.svg">
  <img alt="A browser reaches pgweb on port 80 and signs in as osquery_reader. pgweb queries PostgreSQL on localhost. The osquery schema holds one foreign table per osquery table; on every scan the osquery_fdw extension sends the query, with its filters, over Thrift to a systemd-owned socket readable by the osquery-fdw group, which relays it to osqueryd's root-only extension socket. osqueryd reads the live host: processes, files, packages, sockets. The extension is compiled from Rust with pgrx into the server's AMI by Packer. The database passwords are in Secrets Manager." src="architecture-light.svg">
</picture>

Regenerate with `python3 make_diagram.py`.

The lab builds in three phases:

- **`01-network/`** (Terraform) is the VPC (`pgosquery-vpc`, 10.0.0.0/24)
  with one public subnet.
- **`02-packer/`** (Packer) bakes `pgosquery-ami-<timestamp>` from Ubuntu
  26.04: osqueryd, PostgreSQL 18, the compiled extension, the socket relay
  and pgweb.
  - **`osquery_fdw/`** is the extension: a pgrx crate (Rust 1.100.1, pgrx
    0.19.2, PostgreSQL 18).
  - **`osquery/`, `systemd/`, `sql/`** are osquery's config, the socket
    relay, and the SQL that creates the database, imports the schema,
    adds browsable views and grants access.
- **`03-server/`** (Terraform) is the security group, the IAM role for SSM,
  the secret and the server, launched from the newest `pgosquery-ami-*`.

## How it works

### Talking to osqueryd

osqueryd listens on a Unix socket, `/var/osquery/osquery.em`, which it
normally uses to load extensions. The protocol is Apache Thrift, and the
service also has a `query(sql)` call that runs any osquery SQL and returns
the rows. `client.rs` speaks it directly: about 300 lines on top of the
`thrift` crate's binary protocol, with no generated code.

Two details make it safe to run inside a database server:

- **Cancellable.** Socket reads wake up every 250 ms to run PostgreSQL's
  interrupt check. Ctrl-C and `statement_timeout` stop a slow osquery call
  within a quarter second instead of waiting for it to finish. Separately,
  a call that gets no bytes for `timeout` seconds (server option, default
  30) fails.
- **Bytes, not UTF-8.** osquery returns whatever the kernel or a file gave
  it. A file name with a stray Latin-1 byte becomes U+FFFD instead of
  failing the query.

### Foreign tables

`IMPORT FOREIGN SCHEMA` lists active tables from `osquery_registry` and
asks each table plugin for its columns. It gets those from Thrift
`call("table", name, {action: columns})`, not `PRAGMA table_info`, because
only the plugin reports each column's option bits. Types map as follows:

| osquery | PostgreSQL | Why |
|---|---|---|
| `TEXT`, `BLOB` | `text` | |
| `INTEGER`, `BIGINT` | `bigint` | osquery stores unsigned 32-bit values (flags, masks) in `INTEGER` columns |
| `UNSIGNED BIGINT` | `numeric` | |
| `DOUBLE` | `double precision` | |

osquery reports a missing value as an empty string. The FDW turns that
into `NULL` for every type except `text`. A value the column type can't
take also becomes `NULL` instead of an error, because it is parsed with
PostgreSQL's soft-error input functions.

### Filter pushdown

Each scan sends osquery only the columns the query uses, plus whatever part
of the `WHERE` clause both engines evaluate the same way:

| Column type | Sent to osquery |
|---|---|
| text | `=`, `LIKE`, `IN (...)` |
| numeric | `=`, `<>`, `<`, `>`, `<=`, `>=`, `IN (...)` |

PostgreSQL still re-checks **every** condition on every row, whether it was
pushed or not, so osquery only has to return a superset. That is why
`LIKE` can be pushed even though SQLite's `LIKE` ignores case.

Some conditions stay in PostgreSQL:
- Ranges on text, because SQLite compares bytes and PostgreSQL uses the
  collation.
- `ILIKE`, `OR`, functions and casts.
- `LIKE` patterns that contain `\`, because SQLite's `LIKE` has no escape
  character.

`LIMIT` and `ORDER BY` are **never** pushed: with a join, or with a filter
that stayed local, a remote `LIMIT` returns the wrong rows. `EXPLAIN VERBOSE`
shows exactly what osquery receives:

```
 Foreign Scan on osquery.deb_packages
   Output: name, version
   Filter: (deb_packages.name ~~ 'openssl%'::text)
   osquery SQL: SELECT "name", "version" FROM "deb_packages" WHERE "name" LIKE 'openssl%'
```

### Required columns and joins

Sixteen tables, including `file`, `hash`, `curl`, `magic`, `yara_process`
and `device_*`, refuse to run unless one of their **required** columns is
constrained. A table can't list every file on the disk, so it has to be
told which path. The import records those columns as a table option, for
example `required 'path,directory'`, and the planner uses it:

- A scan that leaves every required column open gets a prohibitive cost.
- For joins on a required column, the FDW offers **parameterized paths**,
  taken from both join clauses and equivalence classes. The planner then
  chooses a nested loop that calls osquery once per outer row, with the
  value filled in:

```
 Nested Loop
   ->  Foreign Scan on osquery.processes p
         osquery SQL: SELECT "name", "path" FROM "processes"
   ->  Foreign Scan on osquery.hash h
         Filter: (h.path = p.path)
         osquery SQL: SELECT "path", "sha256" FROM "hash" WHERE "path" = $1
```

The same mechanism serves `$1` in prepared statements, including generic
plans, and `LATERAL` subqueries. Each value is computed when the scan
starts and inlined as a literal. When the value is `NULL`, the FDW returns
no rows and doesn't call osquery at all.

Tables without required columns aren't parameterized. A hash join over one
full scan of each table beats one osquery call per row.

### The socket relay

osqueryd creates its socket as `root:root 0755`. It creates it again the
same way every time its watchdog restarts the worker process, so a
`chmod` after startup doesn't last. Instead, systemd owns a second socket,
`/run/osquery-fdw/osquery.em` (`root:osquery-fdw 0660`; `postgres` is in
that group), and `systemd-socket-proxyd` relays each connection to
osqueryd's real socket. This is `osquery-fdw.socket` + `osquery-fdw.service`.

### `osquery_query()`

For osquery SQL that foreign tables can't express, such as osquery-side
joins, osquery functions or `PRAGMA`:

```sql
SELECT * FROM osquery_query('SELECT name, version FROM os_version');
-- {"name": "Ubuntu", "version": "26.04.1 LTS (Resolute Raccoon)"}
```

It returns one `jsonb` object per row, with every value a string.
`EXECUTE` is revoked from `PUBLIC`, so in this lab only `postgres` can call
it.

## How it builds and boots

1. Terraform builds the network (`01-network`).
2. Packer launches a `c7i.xlarge` builder from Canonical's Ubuntu 26.04
   image and runs `02-packer/scripts/build_ami.sh`:
   - installs PostgreSQL 18 with its server headers, plus clang
   - installs osquery 5.24.1 from the upstream `.deb` (checksum pinned)
   - installs the socket relay
   - installs Rust 1.100.1 and cargo-pgrx 0.19.2, then compiles and
     installs the extension. This takes most of the build.
   - checks that the extension loads and reaches osqueryd through the relay
   - installs pgweb 0.17.0 on port 80, with no saved connection
   - removes Rust, the build tree and the build-only packages, plus
     osquery's state, so each server starts fresh
3. Terraform builds the role, the secret (two 24-character passwords) and
   the server (`t3.medium`, IMDSv2 only) from that AMI (`03-server`).
4. At boot, cloud-init passes the passwords to
   `/opt/pgosquery/configure_server.sh` (`/root/userdata.log`). It creates
   `osquerydb`, the roles, the extension and server, imports the schema,
   creates the `osquery_views` views and grants access
   (`/root/db_setup.log`).
5. It runs a smoke test as `osquery_reader` over TCP: table count, OS
   version, a `file` lookup and the processes-to-hash join
   (`/root/smoke.log`).
6. It writes `/root/bootstrap.done`, which `validate.sh` waits for.

## Security

```
internet ─80─▶ pgosquery-server (pgweb)
```

`pgosquery-http-sg` allows TCP/80 only. There is no 5432 rule: PostgreSQL
listens on localhost and is reached through pgweb on the same host. There
is no SSH either; use SSM Session Manager.

Reading these tables shows **root's view of the host**: every process's
command line, every user, every file the query names. The grants are the
security boundary:

- `osquery_reader` (the pgweb login) has `SELECT` on the imported tables
  except `curl` and `curl_certificate`, which make the host open outbound
  connections, and `carves`, which can start a file carve. It has no access
  to `osquery_query()`. Its `statement_timeout` is 2 minutes.
- IMDSv2 is required. Even an allowed `curl` query, which makes only GET
  requests, can't fetch the instance role's credentials.
- Anyone who can run code as the `postgres` OS user can reach the socket.
  In practice that means any PostgreSQL superuser, through `COPY ...
  PROGRAM`.

## Prerequisites

* [An AWS Account](https://aws.amazon.com/console/)
* [Install AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
* [Install Terraform](https://developer.hashicorp.com/terraform/install)
* [Install Packer](https://developer.hashicorp.com/packer/install)
* [Install jq](https://jqlang.github.io/jq/download/)

If this is your first time watching our content, we recommend starting with
this video: [AWS + Terraform: Easy Setup](https://youtu.be/BCMQo0CB9wk).

## Deploy

```bash
git clone https://github.com/mamonaco1973/aws-postgres-osquery.git
cd aws-postgres-osquery
./apply.sh       # network, then the AMI (Packer), then the server
```

Everything deploys to `us-east-2`. `apply.sh` ends by running
`validate.sh`. The whole run takes about 20 minutes, nearly all of it the
Packer build; the server itself boots in a couple of minutes. `validate.sh`
waits for it to finish bootstrapping and prints:

```
==========================================================================
 aws-postgres-osquery - Quick Start
==========================================================================

NOTE: pgweb URL:         http://ec2-203-0-113-10.us-east-2.compute.amazonaws.com
NOTE: Instance ID:       i-0123456789abcdef0
NOTE: osquery tables:    163
NOTE: OS (via osquery):  Ubuntu 26.04.1 LTS (Resolute Raccoon)

NOTE: Host:              localhost
NOTE: Port:              5432
NOTE: Database:          osquerydb
NOTE: Username:          osquery_reader
NOTE: Password:          <the osquery_reader password from Secrets Manager>
NOTE: SSL mode:          disable

NOTE: Server shell:      aws ssm start-session --region us-east-2 --target i-0123456789abcdef0
```

## Try it

Open the pgweb URL and sign in with the settings above. The tables are in
the `osquery` schema, as foreign tables. pgweb's sidebar doesn't list
foreign tables, so the lab also creates schema **`osquery_views`**: one
plain view per table, which the sidebar does show. Click one to browse its
rows. A simple view is unpacked into the query before planning, so filters
and joins on a view still reach osquery exactly as on the foreign table.
Two groups have no view:

- The 16 tables with required columns (`file`, `hash`, `magic` and
  others). Clicking one would run it with no `WHERE` clause, which osquery
  always refuses. Query them from the Query tab.
- `curl`, `curl_certificate` and `carves`, which `osquery_reader` can't
  read (see [Security](#security)).

The views use `security_invoker`, so they check the caller's privileges on
the foreign table and can't widen what `osquery_reader` sees.

These queries are in
[`02-packer/sql/queries.sql`](02-packer/sql/queries.sql). Paste them into
pgweb's Query tab:

```sql
-- What is this machine?
SELECT o.name, o.version, k.version AS kernel, s.cpu_brand, s.physical_memory
FROM osquery.os_version o, osquery.kernel_info k, osquery.system_info s;

-- The ten processes using the most memory.
SELECT pid, name, uid, pg_size_pretty(resident_size) AS rss, cmdline
FROM osquery.processes
ORDER BY resident_size DESC NULLS LAST
LIMIT 10;

-- Who listens on which port (both tables from osquery, joined in PostgreSQL).
SELECT l.address, l.port, l.protocol, p.name, p.pid
FROM osquery.listening_ports l
JOIN osquery.processes p USING (pid)
WHERE l.port <> 0
ORDER BY l.port;

-- Filter pushdown: see what osquery receives.
EXPLAIN (VERBOSE, COSTS OFF)
SELECT name, version FROM osquery.deb_packages WHERE name LIKE 'openssl%';

-- A required column, supplied by a constant ...
SELECT path, mode, uid, size, to_timestamp(mtime) AS modified
FROM osquery.file
WHERE path LIKE '/etc/ssh/%';

-- ... or by a join (one hash lookup per running binary).
SELECT DISTINCT p.name, p.path, left(h.sha256, 16) AS sha256_prefix
FROM osquery.processes p
JOIN osquery.hash h ON h.path = p.path
ORDER BY p.name;

-- PostgreSQL's own sessions, with the OS view of each backend process.
SELECT a.pid, a.usename, a.application_name, a.state,
       pg_size_pretty(p.resident_size) AS rss,
       p.user_time + p.system_time AS cpu_ms
FROM pg_stat_activity a
JOIN osquery.processes p ON p.pid = a.pid
ORDER BY a.pid;
```

### Browsing with views

These are also in `queries.sql`. Every view in `osquery_views` is also in
pgweb's sidebar, so you can click one instead of writing a query.

```sql
-- Which views exist (149 on a fresh lab).
SELECT table_name FROM information_schema.views
WHERE table_schema = 'osquery_views'
ORDER BY 1;

-- One-row tables read well as a view.
SELECT * FROM osquery_views.uptime;

-- A filter on a view is still pushed to osquery.
SELECT id, active_state, sub_state
FROM osquery_views.systemd_units
WHERE id LIKE 'osquery%' OR id LIKE 'pgweb%' OR id LIKE 'postgresql%'
ORDER BY id;

-- Views join like tables.
SELECT l.port, l.protocol, p.name
FROM osquery_views.listening_ports l
JOIN osquery_views.processes p USING (pid)
WHERE l.port <> 0
ORDER BY l.port;
```

A view can also be joined to a foreign table that has no view. Because
the view is inlined, the plan is the same parameterized nested loop as
with the foreign tables alone:

```sql
EXPLAIN (VERBOSE, COSTS OFF)
SELECT p.name, h.sha256
FROM osquery_views.processes p JOIN osquery.hash h ON h.path = p.path;
```

```
 Nested Loop
   ->  Foreign Scan on osquery.processes
         osquery SQL: SELECT "name", "path" FROM "processes"
   ->  Foreign Scan on osquery.hash h
         Filter: (h.path = processes.path)
         osquery SQL: SELECT "path", "sha256" FROM "hash" WHERE "path" = $1
```

`EXPLAIN` names the foreign table (`osquery.processes`), not the view: by
the time the query is planned, the view has already been replaced by the
table under it.

### Listing tables and required columns

To list the tables, run `SELECT foreign_table_name FROM
information_schema.foreign_tables WHERE foreign_table_schema = 'osquery'`.
To see a table's required columns, run `\d osquery.file` in psql (the FDW
options line) or check `pg_foreign_table.ftoptions`.

## Limits

- **One host.** The FDW talks to the osqueryd on the same machine. Querying
  a fleet would need a remote transport, such as one foreign server per
  host or a central osquery manager's API.
- **Read-only.** There is no `INSERT`, `UPDATE` or `DELETE`, although
  osquery has a few writable tables.
- **No statistics.** The planner assumes 1000 rows for a full scan and 10
  for a parameterized probe. Big joins between two osquery tables are
  planned on guesses.
- **Each scan is a fresh call.** Querying the same table twice in one
  statement calls osquery twice, and the two snapshots can differ. A
  rescan with the same parameters reuses the first result.
- **osquery's own limits apply.** `osqueryd.service` runs with
  `CPUQuota=20%`, so a big hash join is throttled. `hash` skips files over
  50 MB (`--read_max`). Event tables (`process_events`, `file_events`) stay
  empty unless osquery's event publishers are configured, and this lab
  doesn't configure them.
- **Cloud metadata tables** (`ec2_instance_metadata`, `ec2_instance_tags`)
  work on EC2. Elsewhere, osquery waits for its own timeout, and the FDW
  reports `osquery did not answer within 30s`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| pgweb doesn't load | The server is still bootstrapping. Run `aws ssm start-session --region us-east-2 --target <id>`, then `sudo tail /root/userdata.log`. |
| Packer build failed | The build output is in the `apply.sh` output. The builder instance is terminated either way; rerun `./apply.sh`. |
| Bootstrap stopped | `sudo tail -50 /root/userdata.log` and `/root/db_setup.log`. |
| `cannot connect to osquery socket ...: Permission denied` | The backend started before `postgres` joined `osquery-fdw`. Run `sudo systemctl restart postgresql`. |
| `osquery closed the connection ... (is osqueryd running?)` | The relay is up but osqueryd isn't. Run `sudo systemctl status osqueryd`. |
| `... was queried without a required column in the WHERE clause` | That's osquery's error. Add a condition on a column listed in the table's `required` option, or join to a table that supplies it. |
| `relation "osquery.x" does not exist` | The table isn't active in this osquery build. Check with `SELECT * FROM osquery.osquery_registry WHERE name = 'x'`. |
| `permission denied for foreign table curl` | Intended. See [Security](#security). |

## Teardown

```bash
./destroy.sh     # server, then every pgosquery-ami-* and its snapshots, then the network
```

## Notes

- **Lab only.** pgweb runs over plain HTTP with no sign-in of its own, and
  the database passwords are in the host's user data. The `osquery_reader`
  password is the only thing between the internet and a root-level view of
  the server.
- `apply.sh` builds a new AMI every run, so the server always gets what is
  in your checkout. Packer uploads the files directly, so local changes
  don't need a push. A production setup would build the `.so` once (for
  example with `cargo pgrx package`) and ship it as a package.
