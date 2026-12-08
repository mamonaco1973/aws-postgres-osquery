# ==============================================================================
# FILE: pgosquery_ami.pkr.hcl
# ==============================================================================
# Phase 2 of 3: bakes the lab's AMI, pgosquery-ami-<timestamp>, from
# Canonical's Ubuntu 26.04 image: osqueryd, PostgreSQL 18, the osquery_fdw
# extension compiled from 02-packer/osquery_fdw, the socket relay and pgweb.
# Compiling here, once, is what keeps the server's boot to a couple of
# minutes. See scripts/build_ami.sh for the steps.
#
# The builder runs in 01-network's public subnet (found by its Name tag) and
# Packer reaches it over SSH with a temporary key and a temporary security
# group open only to this machine's public IP. The lab files are uploaded
# from this checkout, so local changes are baked in without a git push.
# ==============================================================================

packer {
  required_plugins {
    amazon = {
      source  = "github.com/hashicorp/amazon"
      version = "~> 1"
    }
  }
}

# ------------------------------------------------------------------------------
# VARIABLES
# ------------------------------------------------------------------------------
# c7i.xlarge: the build is CPU-bound (cargo-pgrx, then the extension) and
# 4 cores roughly halve it compared with 2. The builder only lives for the
# build; the server itself runs on something smaller.
# ------------------------------------------------------------------------------
variable "region" {
  type    = string
  default = "us-east-2"
}

variable "instance_type" {
  type    = string
  default = "c7i.xlarge"
}

locals {
  timestamp = regex_replace(timestamp(), "[- TZ:]", "")
}

# ==============================================================================
# SOURCE: UBUNTU 26.04 BUILDER
# ==============================================================================

source "amazon-ebs" "pgosquery" {
  region        = var.region
  instance_type = var.instance_type
  ami_name      = "pgosquery-ami-${local.timestamp}"

  # ----------------------------------------------------------------------------
  # BASE IMAGE
  # ----------------------------------------------------------------------------
  # Owner pinned to Canonical so a look-alike public AMI can never match.
  # ----------------------------------------------------------------------------
  source_ami_filter {
    filters = {
      name                = "ubuntu/images/hvm-ssd-gp3/ubuntu-resolute-26.04-amd64-server-*"
      virtualization-type = "hvm"
      root-device-type    = "ebs"
    }
    owners      = ["099720109477"]
    most_recent = true
  }

  # ----------------------------------------------------------------------------
  # NETWORK
  # ----------------------------------------------------------------------------
  subnet_filter {
    filters = {
      "tag:Name" = "pgosquery-subnet-1"
    }
  }
  associate_public_ip_address               = true
  temporary_security_group_source_public_ip = true

  ssh_username = "ubuntu"
  ssh_timeout  = "10m"

  # ----------------------------------------------------------------------------
  # ROOT DISK
  # ----------------------------------------------------------------------------
  # 16 GB: the Rust toolchain and build tree need ~5 GB during the build.
  # They are deleted before the snapshot, but the snapshot keeps the volume
  # size, so this is also the server's minimum root disk.
  # ----------------------------------------------------------------------------
  launch_block_device_mappings {
    device_name           = "/dev/sda1"
    volume_size           = 16
    volume_type           = "gp3"
    delete_on_termination = true
  }

  # Registering a 16 GB snapshot can outlast the plugin's default wait.
  aws_polling {
    delay_seconds = 15
    max_attempts  = 120
  }

  run_tags = {
    Name = "pgosquery-packer-builder"
  }

  tags = {
    Name = "pgosquery-ami-${local.timestamp}"
  }
}

# ==============================================================================
# BUILD
# ==============================================================================

build {
  sources = ["source.amazon-ebs.pgosquery"]

  # ----------------------------------------------------------------------------
  # UPLOAD THE LAB FILES
  # ----------------------------------------------------------------------------
  # No trailing slash on the sources: each directory lands as itself under
  # /tmp/pgosquery. A local osquery_fdw/target/ would be uploaded too; keep
  # build output outside the tree (CARGO_TARGET_DIR).
  # ----------------------------------------------------------------------------
  provisioner "shell" {
    inline = ["mkdir -p /tmp/pgosquery"]
  }

  provisioner "file" {
    sources = [
      "${path.root}/osquery",
      "${path.root}/osquery_fdw",
      "${path.root}/systemd",
      "${path.root}/sql",
      "${path.root}/scripts",
    ]
    destination = "/tmp/pgosquery/"
  }

  # ----------------------------------------------------------------------------
  # BUILD AND BAKE
  # ----------------------------------------------------------------------------
  provisioner "shell" {
    execute_command = "sudo -E bash '{{ .Path }}'"
    script          = "${path.root}/scripts/build_ami.sh"
  }
}
