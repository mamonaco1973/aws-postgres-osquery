# ==============================================================================
# LAB AMI (BUILT BY 02-PACKER)
# ==============================================================================
# The newest pgosquery-ami-* in this account. apply.sh builds one before this
# phase runs; destroy.sh deregisters them all.
# ==============================================================================

data "aws_ami" "pgosquery" {
  most_recent = true
  owners      = ["self"]

  filter {
    name   = "name"
    values = ["pgosquery-ami-*"]
  }
}

# ==============================================================================
# NETWORK (BUILT BY 01-NETWORK)
# ==============================================================================

data "aws_vpc" "pgosquery_vpc" {
  filter {
    name   = "tag:Name"
    values = ["pgosquery-vpc"]
  }
}

data "aws_subnet" "pgosquery_subnet" {
  filter {
    name   = "tag:Name"
    values = ["pgosquery-subnet-1"]
  }
}

# ==============================================================================
# RESOURCE: PGOSQUERY SERVER
# ==============================================================================
# One host runs osqueryd, PostgreSQL 18 with the osquery_fdw extension
# (compiled into the AMI by 02-packer) and pgweb. The extension talks to
# osqueryd over a local Unix socket, which is exactly what a managed
# database can't do.
# ==============================================================================

resource "aws_instance" "pgosquery_server" {

  # ----------------------------------------------------------------------------
  # AMI AND INSTANCE TYPE
  # ----------------------------------------------------------------------------
  # Nothing is compiled at boot, so a small burstable instance is enough
  # for osqueryd, PostgreSQL and pgweb.
  # ----------------------------------------------------------------------------
  ami           = data.aws_ami.pgosquery.id
  instance_type = "t3.medium"

  # ----------------------------------------------------------------------------
  # ROOT DISK
  # ----------------------------------------------------------------------------
  # 16 GB: the AMI's snapshot size, the smallest the root disk can be.
  # ----------------------------------------------------------------------------
  root_block_device {
    volume_size = 16
    volume_type = "gp3"
  }

  # ----------------------------------------------------------------------------
  # NETWORKING
  # ----------------------------------------------------------------------------
  subnet_id                   = data.aws_subnet.pgosquery_subnet.id
  vpc_security_group_ids      = [aws_security_group.pgosquery_http_sg.id]
  associate_public_ip_address = true

  # ----------------------------------------------------------------------------
  # IAM / SSM ACCESS
  # ----------------------------------------------------------------------------
  # No key pair: shell access is SSM only.
  # ----------------------------------------------------------------------------
  iam_instance_profile = aws_iam_instance_profile.pgosquery_ssm_profile.name

  # ----------------------------------------------------------------------------
  # INSTANCE METADATA: IMDSv2 ONLY, ONE HOP
  # ----------------------------------------------------------------------------
  # osquery's curl table makes HTTP GET requests from this host. With IMDSv1
  # off (tokens need a PUT) it can't read the instance role's credentials
  # from 169.254.169.254, whoever is allowed to query it.
  # ----------------------------------------------------------------------------
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # ----------------------------------------------------------------------------
  # USER DATA
  # ----------------------------------------------------------------------------
  # The passwords are injected here, the same way aws-postgres does it. Anyone
  # with ec2:DescribeInstanceAttribute can read them: acceptable for a lab.
  # ----------------------------------------------------------------------------
  user_data = templatefile("${path.module}/scripts/install_server.sh", {
    POSTGRES_PASSWORD       = random_password.postgres_password.result
    OSQUERY_READER_PASSWORD = random_password.osquery_reader_password.result
  })

  # Re-run cloud-init on a new instance when the bootstrap script changes.
  # A new AMI replaces the instance anyway.
  user_data_replace_on_change = true

  tags = {
    Name = "pgosquery-server"
  }
}

# ==============================================================================
# OUTPUTS
# ==============================================================================
# validate.sh addresses the instance by ID over SSM.
# ==============================================================================

output "instance_id" {
  value = aws_instance.pgosquery_server.id
}

output "public_dns" {
  value = aws_instance.pgosquery_server.public_dns
}
