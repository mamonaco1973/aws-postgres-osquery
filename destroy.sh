#!/bin/bash
# ==============================================================================
# FILE: destroy.sh
# ==============================================================================
# ORCHESTRATION SCRIPT: POSTGRES OSQUERY FDW LAB TEARDOWN
# ==============================================================================
# Destroys everything apply.sh built, in reverse order. The secret is
# deleted immediately (recovery_window_in_days = 0), so a redeploy can reuse
# its name.
#
# High-level flow:
#   1) Set the AWS default region for CLI and Terraform.
#   2) Destroy the server, IAM role and secret (03-server).
#   3) Deregister every pgosquery-ami-* and delete its snapshots.
#   4) Destroy the network (01-network).
#
# Notes:
# - This script assumes the infrastructure was created via Terraform.
# - Resources are destroyed without confirmation using auto-approve.
# ==============================================================================

set -euo pipefail

# ==============================================================================
# SET AWS DEFAULT REGION
# ==============================================================================
# Export the AWS region used by Terraform and AWS CLI commands.
# ==============================================================================
# AWS_REGION is set too: the CLI gives it precedence over
# AWS_DEFAULT_REGION, so an inherited AWS_REGION would otherwise win.
export AWS_DEFAULT_REGION="us-east-2"
export AWS_REGION="us-east-2"

# ==============================================================================
# STEP 1: DESTROY THE SERVER
# ==============================================================================
cd 03-server
terraform init
terraform destroy -auto-approve
cd ..

# ==============================================================================
# STEP 2: DEREGISTER THE AMIS
# ==============================================================================
# Packer images aren't in Terraform state. Every apply builds a new one, so
# remove them all, and the EBS snapshots behind them, which deregistering
# alone leaves behind (and keeps billing for).
# ==============================================================================
for ami in $(aws ec2 describe-images --owners self \
    --filters "Name=name,Values=pgosquery-ami-*" \
    --query 'Images[].ImageId' --output text); do
  snaps=$(aws ec2 describe-images --image-ids "$ami" \
    --query 'Images[0].BlockDeviceMappings[].Ebs.SnapshotId' --output text)
  echo "NOTE: Deregistering $ami"
  aws ec2 deregister-image --image-id "$ami"
  for snap in $snaps; do
    [ "$snap" = "None" ] && continue
    echo "NOTE: Deleting snapshot $snap"
    aws ec2 delete-snapshot --snapshot-id "$snap"
  done
done

# ==============================================================================
# STEP 3: DESTROY THE NETWORK
# ==============================================================================
cd 01-network
terraform init
terraform destroy -auto-approve
cd ..
