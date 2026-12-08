#!/bin/bash
# ==============================================================================
# FILE: apply.sh
# ==============================================================================
# ORCHESTRATION SCRIPT: POSTGRES OSQUERY FDW LAB DEPLOYMENT AND VALIDATION
# ==============================================================================
# Builds the lab (one Ubuntu 26.04 host running osqueryd, PostgreSQL 18
# with the osquery_fdw extension, and pgweb) and waits until it has finished
# bootstrapping. The extension is compiled once, into the AMI, by Packer:
# allow ~20 minutes in all, nearly all of it the AMI build.
#
# High-level flow:
#   1) Validate local environment prerequisites.
#   2) Set the AWS default region for CLI, Terraform and Packer.
#   3) Phase 1: the VPC and public subnet (01-network).
#   4) Phase 2: a fresh pgosquery-ami-* with Packer (02-packer).
#   5) Phase 3: the secret, IAM role and server (03-server).
#   6) Wait for cloud-init to finish and print the connection details.
#
# Notes:
# - This script is written to fail fast if any prerequisite step fails.
# - Terraform is executed non-interactively using auto-approve.
# ==============================================================================

# Enable strict shell behavior:
#   -e  Exit immediately on error
#   -u  Treat unset variables as errors
#   -o pipefail  Fail pipelines if any command fails
set -euo pipefail

# ==============================================================================
# STEP 0: ENVIRONMENT VALIDATION
# ==============================================================================
# Verify that all required tools, credentials, and environment variables
# are present before proceeding.
# ==============================================================================
# Abort immediately if the environment validation fails.
if ! ./check_env.sh; then
  echo "ERROR: Environment check failed. Exiting."
  exit 1
fi

# ==============================================================================
# STEP 1: SET AWS DEFAULT REGION
# ==============================================================================
# Export the AWS region used by Terraform, Packer and AWS CLI commands.
# ==============================================================================
# AWS_REGION is set too: the CLI gives it precedence over
# AWS_DEFAULT_REGION, so an inherited AWS_REGION would otherwise win.
export AWS_DEFAULT_REGION="us-east-2"
export AWS_REGION="us-east-2"

# ==============================================================================
# STEP 2: TERRAFORM - BUILD THE NETWORK
# ==============================================================================
# VPC, internet gateway and the public subnet Packer and the server use.
# ==============================================================================
echo "NOTE: Building the network."

cd 01-network
terraform init
terraform apply -auto-approve
cd ..

# ==============================================================================
# STEP 3: PACKER - BUILD THE AMI
# ==============================================================================
# Always builds a new image, so the server gets whatever is in this
# checkout. 03-server picks the newest pgosquery-ami-*.
# ==============================================================================
echo "NOTE: Building the pgosquery AMI with Packer (~15-20 minutes)."

cd 02-packer
packer init .
packer build -color=false .
cd ..

# ==============================================================================
# STEP 4: TERRAFORM - BUILD THE SERVER
# ==============================================================================
# IAM role, secret, security group and the pgosquery-server instance.
# ==============================================================================
echo "NOTE: Building the postgres osquery lab server."

cd 03-server
terraform init
terraform apply -auto-approve
cd ..

# ==============================================================================
# STEP 5: POST-DEPLOYMENT VALIDATION
# ==============================================================================
# Wait for the bootstrap marker over SSM, then print the pgweb URL and how
# to fetch the password.
# ==============================================================================
./validate.sh
