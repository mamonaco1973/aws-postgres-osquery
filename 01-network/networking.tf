# ==============================================================================
# VPC FOR THE POSTGRES OSQUERY LAB
# ==============================================================================
# One small VPC with a single public subnet. Everything in this lab runs on one
# EC2 instance, so there is nothing to spread across availability zones.
# Phase 1 of 3: Packer (02-packer) builds its AMI in this subnet, and the
# server (03-server) runs in it. Both find it by its Name tag.
# Names carry a "pgosquery-" prefix so this stack can sit next to aws-postgres
# and aws-osquery-fleet in the same account without colliding.
# ==============================================================================

resource "aws_vpc" "pgosquery_vpc" {
  cidr_block = "10.0.0.0/24"

  # The instance's public DNS name is what validate.sh prints for pgweb.
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "pgosquery-vpc"
  }
}

# ==============================================================================
# INTERNET GATEWAY AND PUBLIC ROUTING
# ==============================================================================
# The Packer builder needs outbound internet for apt, rustup, crates.io and
# the osquery and pgweb downloads, and inbound SSH from the machine running
# Packer. The server needs outbound for SSM and inbound HTTP for pgweb.
# ==============================================================================

resource "aws_internet_gateway" "pgosquery_igw" {
  vpc_id = aws_vpc.pgosquery_vpc.id

  tags = {
    Name = "pgosquery-igw"
  }
}

resource "aws_route_table" "pgosquery_public_rt" {
  vpc_id = aws_vpc.pgosquery_vpc.id

  tags = {
    Name = "pgosquery-public-rt"
  }
}

resource "aws_route" "pgosquery_default_route" {
  route_table_id         = aws_route_table.pgosquery_public_rt.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.pgosquery_igw.id
}

# ==============================================================================
# PUBLIC SUBNET
# ==============================================================================

resource "aws_subnet" "pgosquery_subnet" {
  vpc_id                  = aws_vpc.pgosquery_vpc.id
  cidr_block              = "10.0.0.0/26"
  map_public_ip_on_launch = true
  availability_zone       = "us-east-2a"

  tags = {
    Name = "pgosquery-subnet-1"
  }
}

resource "aws_route_table_association" "pgosquery_public_rta" {
  subnet_id      = aws_subnet.pgosquery_subnet.id
  route_table_id = aws_route_table.pgosquery_public_rt.id
}
