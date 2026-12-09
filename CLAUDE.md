# CLAUDE.md — aws-postgres-osquery

## What This Project Does

One Ubuntu 26.04 EC2 host running osqueryd, PostgreSQL 18 and pgweb, plus
`osquery_fdw`: a PostgreSQL foreign data wrapper written in Rust (pgrx) that
exposes every osquery table as a foreign table in schema `osquery`
(`IMPORT FOREIGN SCHEMA`). Queries go to osqueryd live over its Thrift
extension socket; nothing is stored.

Three phases: `01-network/` (Terraform: VPC, subnet), `02-packer/` (Packer:
`pgosquery-ami-<timestamp>` with osqueryd, PG 18, the compiled extension,
the relay and pgweb), `03-server/` (Terraform: SG, IAM, secret, instance
from the newest `pgosquery-ami-*`). Boot only runs the SQL and a smoke test.

## Commands

```bash
./check_env.sh          # aws, terraform, packer, jq in PATH + STS check
./apply.sh              # network, packer build (always new AMI), server, validate
./validate.sh           # wait for /root/bootstrap.done over SSM, print URL
./destroy.sh            # server, deregister AMIs + snapshots, network
python3 -B make_diagram.py   # regenerate architecture-{light,dark}.svg
```

`apply.sh` and `destroy.sh` export both `AWS_DEFAULT_REGION` and `AWS_REGION`.
Packer uploads `02-packer/{osquery,osquery_fdw,systemd,sql,scripts}` from
the local checkout, so no push is needed before a deploy. Keep
`osquery_fdw/target/` out of the tree or it gets uploaded too. 03-server
finds the network by Name tag and the AMI by name (`owners = self`).

Local development (no AWS): a Docker container from `ubuntu:26.04` with
`postgresql postgresql-server-dev-18 build-essential clang libclang-dev
pkg-config`, the osquery .deb, rustup, `cargo install --locked cargo-pgrx
--version 0.19.2`, `cargo pgrx init --pg18 /usr/lib/postgresql/18/bin/pg_config`.
Run osqueryd by hand (`--extensions_socket=...`), point the server's
`socket` option at it, `cargo pgrx install --release --pg-config ...` with
`CARGO_TARGET_DIR` outside the repo. Files the container writes into a bind
mount come out root-owned (chown them back).

## Architecture

```
VPC pgosquery-vpc 10.0.0.0/24 (us-east-2)
  └── pgosquery-subnet-1 10.0.0.0/26 (us-east-2a, public, IGW)
        ├── pgosquery-packer-builder  c7i.xlarge, only during packer build
        └── pgosquery-server  t3.medium, pgosquery-ami-*, 16 GB gp3, SSM only,
              │                IMDSv2 required (hop limit 1)
              ├── osqueryd 5.24.1      /var/osquery/osquery.em (root 0755)
              ├── osquery-fdw.socket   /run/osquery-fdw/osquery.em
              │     root:osquery-fdw 0660 → systemd-socket-proxyd → osqueryd
              ├── PostgreSQL 18.x      localhost:5432, db osquerydb
              │     ├── osquery schema  166 foreign tables, server "osquery"
              │     └── osquery_views   149 views (pgweb sidebar; no required/
              │                         revoked tables), security_invoker
              ├── pgweb 0.17.0         0.0.0.0:80, no saved connection
              └── /opt/pgosquery       sql/, configure_server.sh (boot)
```

Names are prefixed `pgosquery-` so the stack coexists with aws-postgres and
aws-osquery-fleet (`osquery-fleet-*`, `osquery-managed-*`).

## Key Files

| File | Purpose |
|------|---------|
| `02-packer/osquery_fdw/src/client.rs` | Thrift binary protocol over the Unix socket: `query(sql)` and `call("table", t, {action: columns})`; interrupt-polling stream |
| `02-packer/osquery_fdw/src/deparse.rs` | WHERE → osquery conditions (`Cond::Fixed` / `Cond::Param`), type families |
| `02-packer/osquery_fdw/src/fdw.rs` | FdwRoutine callbacks: paths (required-column costing, parameterized paths), plan, scan, explain, import |
| `02-packer/osquery_fdw/src/lib.rs` | handler (raw V1 C function), validator, `osquery_query()`, extension SQL |
| `02-packer/osquery_fdw/rust-toolchain.toml` | Rust 1.100.1 pin |
| `02-packer/osquery/` | `osquery.conf`, `osquery.flags` |
| `02-packer/systemd/osquery-fdw.{socket,service}` | the socket relay |
| `02-packer/sql/01-database-roles.sql`, `02-osquery-fdw.sql` | db + roles; extension, server, import, grants |
| `02-packer/sql/03-browse-views.sql` | `osquery_views`: a view per foreign table, because pgweb 0.17's sidebar omits foreign tables; rebuilt after 02's DROP SCHEMA CASCADE |
| `02-packer/sql/queries.sql` | README "Try it" walkthrough |
| `02-packer/pgosquery_ami.pkr.hcl` | builder in pgosquery-subnet-1, temp SG from this IP, 16 GB root, uploads lab files |
| `02-packer/scripts/build_ami.sh` | packages, osquery, relay, Rust build, build-time FDW check, pgweb, then purge Rust/build pkgs/osquery.db |
| `02-packer/scripts/configure_server.sh` | baked to /opt/pgosquery; boot: SQL 01–03, smoke test, marker |
| `03-server/scripts/install_server.sh` | user data: passwords → configure_server.sh |

## Auth Pattern

- AWS: local CLI credentials (SSO). Region `us-east-2`.
- Secret `pgosquery-postgres-credentials`: `postgres_password`,
  `osquery_reader_password`, host/port/database; `recovery_window_in_days = 0`.
  Passwords also reach the instance via user data (lab only).
- PostgreSQL: `postgres` superuser; `osquery_reader` LOGIN, USAGE on schema
  `osquery`, SELECT on all foreign tables except `curl`, `curl_certificate`,
  `carves`; no EXECUTE on `osquery_query` (revoked from PUBLIC, and it lives
  in `public`, which is revoked too); `statement_timeout 2min`.
- OS: group `osquery-fdw` owns the relay socket; `postgres` is a member.

## Logs

| Where | What |
|---|---|
| `apply.sh` output | Packer build (rustup, cargo-pgrx, extension) |
| `/root/userdata.log` | cloud-init + configure_server.sh |
| `/root/db_setup.log` | SQL 01–03 output (imported table count) |
| `/root/smoke.log` | sample queries as osquery_reader |
| `/root/pgweb.log` | pgweb service status at boot |
| `/root/bootstrap.done` | marker validate.sh waits for |
| `/var/log/osquery/` | osqueryd logs |

## Verified (container, 2026-12-08)

Ubuntu 26.04.1, PostgreSQL 18.7, osquery 5.24.1, Rust 1.100.1, pgrx 0.19.2.
Deployed 2026-12-08 (Packer layout, two apply runs + destroy): apply ~13
min. Packer build script ~6 min on c7i.xlarge (Rust build ~3 min); server
bootstrap ~25 s; 2.2 GB used of 16 GB. validate's "osquery tables: 163" is
the reader's view (information_schema hides the 3 revoked tables; 166
imported). queries.sql #9 errors on purpose (required column). ec2_*
tables work on EC2. `autoremove` alone left clang-21/llvm-21-dev (~800 MB):
build_ami.sh diffs dpkg lists around the build-package install instead.

- 166 active tables import in ~110 ms. Every table except the 16 with
  required columns (and ec2_*, which need IMDS) scans without error.
- osquery ColumnOptions via `call("table", t, {action: columns})` → `op`:
  INDEX 1, REQUIRED 2, ADDITIONAL 4, OPTIMIZED 8, HIDDEN 16 (64 also seen
  on hash columns). `PRAGMA table_xinfo` does NOT expose REQUIRED, and
  `getQueryColumns` / `LIMIT 0` / `WHERE 1=0` don't trigger osquery's
  required-column check (it runs in xFilter). Multiple REQUIRED columns
  mean any one of them (`file` works with only `directory`).
- osqueryd's socket is created `0755 root:root`, and re-created that way
  when the watchdog restarts the worker (verified by killing the worker).
  A default ACL on the directory is inherited but masked to r-x by the
  explicit 0755. Hence the systemd relay.
- Through the relay, osqueryd down = accept then close → thrift
  `NotOpen`; reported as "is osqueryd running?".
- supabase-wrappers 0.2.4 (pgrx 0.19.2, pg18 feature) was rejected: it
  pushes LIMIT from `parse->limitCount` even with joins or unpushed quals
  (wrong results), and emits a WARNING with a node dump for every
  unsupported qual.
- `statement_timeout` cancels a blocked osquery call in ~3.0 s (250 ms
  poll + CHECK_FOR_INTERRUPTS via pgrx's guarded binding).
- Generic plans (`plan_cache_mode = force_generic_plan`) push `$1`;
  NULL parameter → 0 rows without calling osquery.
- Fresh-container build (apt + rustup + cargo-pgrx + extension) took
  ~10 min on 4 cores: cargo-pgrx 4 min, extension 1m42s.
- `hash` returns empty sha256 for files > 50 MB (osqueryd itself).

## Code Commenting Standards

- Comment lines ≤ 80 characters; comment the why, not the what.
- 80-wide `# ====` section and `# ----` subsection headers in `.tf`, `.sh`,
  `.py`; `// ====` in Rust.
- Shell: `set -euo pipefail`; idempotent where possible, and say so when not.
- Python: stdlib only, Google-style docstrings, run with `-B`.
