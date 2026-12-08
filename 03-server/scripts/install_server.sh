#!/bin/bash
# ==============================================================================
# FILE: install_server.sh  (cloud-init user data, rendered by templatefile)
# ==============================================================================
# The AMI (02-packer) already holds osqueryd, PostgreSQL, the compiled
# osquery_fdw extension and pgweb. This stage only passes the two
# passwords to /opt/pgosquery/configure_server.sh, which creates the
# database and roles, imports the osquery schema and runs a smoke test.
# templatefile() rewrites every dollar-brace expression, so the real work
# stays in that plain-bash script.
#
# Logs:
#   /root/userdata.log   everything from this stage and configure_server.sh
#   /root/db_setup.log   PostgreSQL roles, extension and schema import
#   /root/smoke.log      sample queries run as osquery_reader
#   /root/pgweb.log      pgweb service status
# Marker:
#   /root/bootstrap.done written last; validate.sh waits for it over SSM.
# ==============================================================================

set -euo pipefail
exec >> /root/userdata.log 2>&1

# ------------------------------------------------------------------------------
# Values injected by Terraform
# ------------------------------------------------------------------------------
export POSTGRES_PASSWORD="${POSTGRES_PASSWORD}"
export OSQUERY_READER_PASSWORD="${OSQUERY_READER_PASSWORD}"

bash /opt/pgosquery/configure_server.sh
