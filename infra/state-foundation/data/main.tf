# =============================================================================
# data/main.tf -- the app's stateful backing services, in the foundation's VPC.
#
# Reads the foundation (VPC / private subnets / app KMS key) by name via data sources -- no
# remote_state, so no state_bucket coupling. Creates Aurora MySQL 8 (the app HARD-REQUIRES MySQL 8:
# ROW_NUMBER) and a Redis replication group, both private + SG-restricted to the VPC CIDR.
#
# OpenSearch (the taxon heatmap) is a heavier follow-up (a domain takes ~15 min); not in this stack yet.
# =============================================================================

provider "aws" {
  region = var.region
}

locals {
  name = "${var.name_prefix}-${var.environment}" # seqtoid-sandbox
  tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
    Foundation  = "data"
  }
}

# --- Foundation lookups -------------------------------------------------------
data "aws_vpc" "this" {
  tags = { Name = "${local.name}-vpc" }
}

data "aws_subnets" "private" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.this.id]
  }
  # Foundation tags private subnets with the internal-elb role.
  tags = { "kubernetes.io/role/internal-elb" = "1" }
}

data "aws_kms_key" "app" {
  key_id = "alias/${local.name}-app"
}

# =============================================================================
# Aurora MySQL 8
# =============================================================================
resource "aws_db_subnet_group" "aurora" {
  name       = "${local.name}-aurora"
  subnet_ids = data.aws_subnets.private.ids
  tags       = local.tags
}

resource "aws_security_group" "aurora" {
  name        = "${local.name}-aurora"
  description = "Aurora MySQL access from within the VPC"
  vpc_id      = data.aws_vpc.this.id
  ingress {
    description = "MySQL from the VPC (EKS pods)"
    from_port   = 3306
    to_port     = 3306
    protocol    = "tcp"
    cidr_blocks = [data.aws_vpc.this.cidr_block]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = local.tags
}

resource "aws_rds_cluster" "aurora" {
  cluster_identifier = local.name
  engine             = "aurora-mysql"
  engine_version     = var.db_engine_version
  database_name      = var.db_name
  master_username    = var.db_username
  # Let RDS create + manage the master password in Secrets Manager (matches the legacy
  # rds-db-credentials pattern; no plaintext password in state/config).
  manage_master_user_password = true

  db_subnet_group_name   = aws_db_subnet_group.aurora.name
  vpc_security_group_ids = [aws_security_group.aurora.id]

  storage_encrypted = true
  kms_key_id        = data.aws_kms_key.app.arn

  # Rehearsal env: minimal backups, no final snapshot, changes apply now.
  backup_retention_period         = 1
  skip_final_snapshot             = true
  apply_immediately               = true
  copy_tags_to_snapshot           = true
  enabled_cloudwatch_logs_exports = ["error", "slowquery"]

  tags = local.tags
}

resource "aws_rds_cluster_instance" "aurora" {
  count                = var.db_instance_count
  identifier           = "${local.name}-${count.index}"
  cluster_identifier   = aws_rds_cluster.aurora.id
  engine               = aws_rds_cluster.aurora.engine
  engine_version       = aws_rds_cluster.aurora.engine_version
  instance_class       = var.db_instance_class
  db_subnet_group_name = aws_db_subnet_group.aurora.name
  publicly_accessible  = false
  tags                 = local.tags
}

# =============================================================================
# Redis
# =============================================================================
resource "aws_elasticache_subnet_group" "redis" {
  name       = "${local.name}-redis"
  subnet_ids = data.aws_subnets.private.ids
  tags       = local.tags
}

resource "aws_security_group" "redis" {
  name        = "${local.name}-redis"
  description = "Redis access from within the VPC"
  vpc_id      = data.aws_vpc.this.id
  ingress {
    description = "Redis from the VPC (EKS pods)"
    from_port   = 6379
    to_port     = 6379
    protocol    = "tcp"
    cidr_blocks = [data.aws_vpc.this.cidr_block]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = local.tags
}

resource "aws_elasticache_replication_group" "redis" {
  replication_group_id = "${local.name}-redis"
  description          = "${local.name} app Redis"
  engine               = "redis"
  engine_version       = var.redis_engine_version
  node_type            = var.redis_node_type
  num_cache_clusters   = 1 # single node -- lean rehearsal; no automatic failover
  port                 = 6379

  subnet_group_name          = aws_elasticache_subnet_group.redis.name
  security_group_ids         = [aws_security_group.redis.id]
  at_rest_encryption_enabled = true
  transit_encryption_enabled = false # in-VPC + SG-restricted; app connects without TLS
  automatic_failover_enabled = false

  apply_immediately = true
  tags              = local.tags
}
