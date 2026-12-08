# ==============================================================================
# DATABASE PASSWORDS
# ==============================================================================
# Two generated passwords: the postgres superuser and osquery_reader, the
# read-only login pgweb users sign in as. Alphanumeric only, so they survive
# shell quoting in cloud-init and copy-paste into pgweb.
# ==============================================================================

resource "random_password" "postgres_password" {
  length  = 24
  special = false
}

resource "random_password" "osquery_reader_password" {
  length  = 24
  special = false
}

# ==============================================================================
# SECRETS MANAGER: pgosquery-postgres-credentials
# ==============================================================================
# One JSON secret holding both passwords. recovery_window_in_days = 0 deletes
# it immediately on destroy, so a redeploy doesn't collide with a secret that
# is still pending deletion.
# ==============================================================================

resource "aws_secretsmanager_secret" "pgosquery_credentials" {
  name                    = "pgosquery-postgres-credentials"
  description             = "PostgreSQL passwords for the osquery FDW lab"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "pgosquery_credentials_version" {
  secret_id = aws_secretsmanager_secret.pgosquery_credentials.id

  secret_string = jsonencode({
    postgres_user           = "postgres"
    postgres_password       = random_password.postgres_password.result
    osquery_reader_user     = "osquery_reader"
    osquery_reader_password = random_password.osquery_reader_password.result
    host                    = "localhost"
    port                    = 5432
    database                = "osquerydb"
  })
}
