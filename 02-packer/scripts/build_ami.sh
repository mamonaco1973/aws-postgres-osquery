#!/bin/bash
# ==============================================================================
# FILE: build_ami.sh   (Packer shell provisioner, run as root)
# ==============================================================================
# Bakes everything that doesn't depend on a password into the AMI:
#   1) packages: PostgreSQL 18 + server headers, the C toolchain and clang
#      (pgrx generates its bindings with bindgen)
#   2) osqueryd from the pinned upstream .deb (checksum verified)
#   3) the socket relay PostgreSQL reaches osqueryd through
#   4) Rust, cargo-pgrx and the osquery_fdw extension, built from source
#   5) a build-time check: the extension really talks to osqueryd
#   6) PostgreSQL config (localhost only) and pgweb on port 80
#   7) cleanup: Rust, the build tree, the build-only packages, osquery's
#      state, so the image is small and every instance starts fresh
#
# Packer uploaded the lab files to /tmp/pgosquery first. The parts the
# server still needs at boot (sql/, configure_server.sh) are installed in
# /opt/pgosquery; 03-server's user data runs configure_server.sh.
# ==============================================================================

set -euo pipefail

SRC=/tmp/pgosquery
LAB=/opt/pgosquery
PG_VER=18
PG_CONFIG="/usr/lib/postgresql/$PG_VER/bin/pg_config"
PG_CONF_DIR="/etc/postgresql/$PG_VER/main/conf.d"

OSQUERY_VER=5.24.1
OSQUERY_DEB="osquery_${OSQUERY_VER}-1.linux_amd64.deb"
OSQUERY_SHA256=c6a37aec1156712cce0fafeb01a3697a2b73a1863a2b39fc3473b07600aea68d
CARGO_PGRX_VER=0.19.2   # must match the pgrx version in Cargo.toml
PGWEB_VER=0.17.0

# Removed again in step 7; the server never compiles anything.
BUILD_PKGS="postgresql-server-dev-$PG_VER build-essential clang libclang-dev \
pkg-config"

export HOME=/root
export DEBIAN_FRONTEND=noninteractive

# ==============================================================================
# 0) Wait for cloud-init
# ==============================================================================
# Packer connects over SSH while cloud-init may still be running apt on
# first boot; two apt runs at once fail on the dpkg lock.
# ==============================================================================
cloud-init status --wait >/dev/null || true

# ==============================================================================
# 1) Packages
# ==============================================================================
timedatectl set-timezone UTC

# The VPC has no IPv6, yet apt on a fresh 26.04 image tries it first and
# can fail every fetch while still exiting 0. Force IPv4 and retry until
# the package we need actually has an install candidate.
echo 'Acquire::ForceIPv4 "true";' > /etc/apt/apt.conf.d/99force-ipv4
for _ in $(seq 1 10); do
  apt-get update -y || true
  apt-cache policy "postgresql-server-dev-$PG_VER" | grep -q 'Candidate: [0-9]' \
    && break
  sleep 10
done
apt-get install -y postgresql curl unzip jq

# Record what is installed before the build-only packages, so step 7 can
# purge exactly what they pulled in. autoremove alone isn't enough: it
# kept clang-21, llvm-21-dev and friends (~800 MB) in the first test build.
dpkg-query -W -f='${Package}\n' | sort > /root/pkgs.before
# shellcheck disable=SC2086
apt-get install -y $BUILD_PKGS
dpkg-query -W -f='${Package}\n' | sort > /root/pkgs.after

# ==============================================================================
# 2) osqueryd
# ==============================================================================
# The upstream .deb, pinned and checksum-checked, rather than the apt repo:
# the extension was built and tested against this exact version.
# ==============================================================================
cd /tmp
curl -fsSL -o "$OSQUERY_DEB" \
  "https://github.com/osquery/osquery/releases/download/$OSQUERY_VER/$OSQUERY_DEB"
echo "$OSQUERY_SHA256  $OSQUERY_DEB" | sha256sum -c -
apt-get install -y "./$OSQUERY_DEB"
rm -f "$OSQUERY_DEB"

install -m 0644 "$SRC/osquery/osquery.conf"  /etc/osquery/osquery.conf
install -m 0644 "$SRC/osquery/osquery.flags" /etc/osquery/osquery.flags
systemctl enable osqueryd
systemctl restart osqueryd

# ==============================================================================
# 3) Socket relay
# ==============================================================================
# postgres joins osquery-fdw, the group of /run/osquery-fdw/osquery.em.
# See systemd/osquery-fdw.socket for why osqueryd's own socket can't be
# opened up directly.
# ==============================================================================
groupadd -f osquery-fdw
usermod -aG osquery-fdw postgres
install -m 0644 "$SRC/systemd/osquery-fdw.socket"  /etc/systemd/system/
install -m 0644 "$SRC/systemd/osquery-fdw.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable osquery-fdw.socket
systemctl restart osquery-fdw.socket

# ==============================================================================
# 4) Build and install osquery_fdw
# ==============================================================================
# Rust lives under /opt/rust and is deleted in step 7. The toolchain version
# comes from osquery_fdw/rust-toolchain.toml. Output goes to the Packer log.
# ==============================================================================
export RUSTUP_HOME=/opt/rust/rustup
export CARGO_HOME=/opt/rust/cargo
export PGRX_HOME=/opt/rust/pgrx
export CARGO_TARGET_DIR=/opt/rust/target
export PATH="$CARGO_HOME/bin:$PATH"

echo "NOTE: $(date -u) build start"
curl -fsSL https://sh.rustup.rs \
  | sh -s -- -y --profile minimal --default-toolchain none --no-modify-path
cd "$SRC/osquery_fdw"
rustup toolchain install   # the one rust-toolchain.toml names
cargo install --locked cargo-pgrx --version "$CARGO_PGRX_VER"
cargo pgrx init --pg$PG_VER "$PG_CONFIG"
cargo pgrx install --release --pg-config "$PG_CONFIG"
echo "NOTE: $(date -u) build done"

# ==============================================================================
# 5) Build-time check
# ==============================================================================
# Fail the Packer build, not the first deploy, if the extension can't load
# or can't reach osqueryd through the relay. Restart (not reload) first:
# postgres must pick up its osquery-fdw membership.
# ==============================================================================
systemctl restart postgresql
for _ in $(seq 1 30); do
  runuser -u postgres -- pg_isready -q && break
  sleep 1
done
for _ in $(seq 1 60); do
  [ -S /var/osquery/osquery.em ] && break
  sleep 1
done

(cd /tmp && runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 <<'SQL'
CREATE DATABASE amicheck;
\connect amicheck
CREATE EXTENSION osquery_fdw;
CREATE SERVER osquery FOREIGN DATA WRAPPER osquery_fdw
  OPTIONS (socket '/run/osquery-fdw/osquery.em');
IMPORT FOREIGN SCHEMA osquery LIMIT TO (os_version) FROM SERVER osquery
  INTO public;
SELECT name, version FROM os_version;
\connect postgres
DROP DATABASE amicheck;
SQL
)

# ==============================================================================
# 6) PostgreSQL config, boot-time files, pgweb
# ==============================================================================
# localhost only: pgweb runs on this host and there is no 5432 ingress.
# ==============================================================================
cat > "$PG_CONF_DIR/osquery-lab.conf" <<'CONF'
listen_addresses = 'localhost'
timezone = 'UTC'
log_timezone = 'UTC'
CONF

# What configure_server.sh needs at boot. queries.sql is the README
# walkthrough, kept on the host for psql users.
install -d -m 0755 "$LAB" "$LAB/sql"
install -m 0644 "$SRC"/sql/*.sql "$LAB/sql/"
install -m 0755 "$SRC/scripts/configure_server.sh" "$LAB/"

# No connection is preconfigured: port 80 is open to the internet, and a
# saved connection would hand root's view of this host to anyone who finds
# the URL.
cd /tmp
curl -fsSL -o pgweb_linux_amd64.zip \
  "https://github.com/sosedoff/pgweb/releases/download/v$PGWEB_VER/pgweb_linux_amd64.zip"
unzip -o pgweb_linux_amd64.zip
install -m 0755 pgweb_linux_amd64 /usr/local/bin/pgweb
rm -f pgweb_linux_amd64.zip pgweb_linux_amd64

cat > /etc/systemd/system/pgweb.service <<'UNIT'
[Unit]
Description=Pgweb - Web UI for PostgreSQL
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/pgweb --listen=80 --bind 0.0.0.0
Restart=on-failure
User=root
WorkingDirectory=/root

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable pgweb

# ==============================================================================
# 7) Cleanup
# ==============================================================================
# The extension is installed under /usr/lib/postgresql and
# /usr/share/postgresql and doesn't need any of this at run time.
# osqueryd is stopped and its database removed, so each instance gets its
# own RocksDB state instead of a copy of the builder's.
# ==============================================================================
rm -rf /opt/rust "$SRC"
comm -13 /root/pkgs.before /root/pkgs.after > /root/pkgs.build
echo "NOTE: purging $(wc -l < /root/pkgs.build) build-only packages"
xargs -r apt-get purge -y < /root/pkgs.build
rm -f /root/pkgs.before /root/pkgs.after /root/pkgs.build
apt-get autoremove -y --purge
apt-get clean
rm -rf /var/lib/apt/lists/*

systemctl stop osqueryd
rm -rf /var/osquery/osquery.db /var/log/osquery/*

# Sanity check that the purge left the extension in place.
test -f "/usr/share/postgresql/$PG_VER/extension/osquery_fdw.control"
ls /usr/lib/postgresql/$PG_VER/lib/osquery_fdw.so

echo "NOTE: $(date -u) AMI build complete"
