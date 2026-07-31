# =============================================================================
# data/main.tf -- the app's stateful backing services, in the foundation's VPC.
#
# Reads the foundation (VPC / private subnets / app KMS key) by name via data sources -- no
# remote_state, so no state_bucket coupling. Creates Aurora MySQL 8 (the app HARD-REQUIRES MySQL 8:
# ROW_NUMBER), a Redis replication group, and the OpenSearch heatmap domain -- all private +
# SG-restricted to the VPC CIDR. Aurora can restore FROM a snapshot (db_snapshot_identifier) to carry
# reference data instead of rebuilding it; OpenSearch is stood up here and its index loaded by a
# separate data-seed step.
# =============================================================================

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  name       = "${var.name_prefix}-${var.environment}" # seqtoid-sandbox
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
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

locals {
  # Restore from a snapshot when one is given; else create a fresh empty cluster.
  db_restore = var.db_snapshot_identifier != ""
  # HA/autoscaling on iff a profile is set (prod-preview). Empty for dev/staging/sandbox/prod -> lean path,
  # so every ha-gated attribute below evaluates to its pre-existing value (zero plan-diff for those envs).
  ha = var.ha_profile != ""
}

resource "aws_rds_cluster" "aurora" {
  cluster_identifier = local.name
  engine             = "aurora-mysql"
  engine_version     = var.db_engine_version
  # On restore, RDS uses the SNAPSHOT's database_name + master_username -- setting them would perpetually
  # diff, so null them out and restore instead. On a fresh create, set them.
  database_name       = local.db_restore ? null : var.db_name
  master_username     = local.db_restore ? null : var.db_username
  snapshot_identifier = local.db_restore ? var.db_snapshot_identifier : null
  # RDS-managed master password in Secrets Manager (no plaintext in state/config). On restore RDS rotates
  # to a fresh managed password; the chamber-seed reads it (and the actual master username) from the
  # cluster, so DB creds auto-match whatever the snapshot carried.
  manage_master_user_password = true

  db_subnet_group_name   = aws_db_subnet_group.aurora.name
  vpc_security_group_ids = [aws_security_group.aurora.id]

  storage_encrypted = true
  kms_key_id        = data.aws_kms_key.app.arn

  # Rehearsal env: minimal backups, no final snapshot, changes apply now. (prod-preview is also a rehearsal
  # that reconstitutes, so it keeps skip_final_snapshot + no deletion_protection -- HA there is about
  # failover + scaling, not backup retention.)
  backup_retention_period         = 1
  skip_final_snapshot             = true
  apply_immediately               = true
  copy_tags_to_snapshot           = true
  enabled_cloudwatch_logs_exports = ["error", "slowquery"]

  # Aurora Serverless v2 (ha_profile only): ACUs autoscale with load between the floor and ceiling. Absent on
  # lean envs, so their provisioned instances are unaffected. Rendered only when local.ha, so no diff for the
  # empty-profile envs. (Serverless v2 uses the default provisioned engine_mode + db.serverless instances.)
  dynamic "serverlessv2_scaling_configuration" {
    for_each = local.ha ? [1] : []
    content {
      min_capacity = var.aurora_min_acu
      max_capacity = var.aurora_max_acu
    }
  }

  # snapshot_identifier is a restore-time input only; ignore drift so re-runs don't try to re-restore.
  lifecycle {
    ignore_changes = [snapshot_identifier]
  }

  tags = local.tags
}

# HA: >=2 instances so RDS spreads a writer + reader across AZs (automatic failover); db.serverless so the
# Serverless v2 scaling config above governs sizing. Lean: the fixed count + provisioned class as before.
resource "aws_rds_cluster_instance" "aurora" {
  count                = local.ha ? max(var.db_instance_count, 2) : var.db_instance_count
  identifier           = "${local.name}-${count.index}"
  cluster_identifier   = aws_rds_cluster.aurora.id
  engine               = aws_rds_cluster.aurora.engine
  engine_version       = aws_rds_cluster.aurora.engine_version
  instance_class       = local.ha ? "db.serverless" : var.db_instance_class
  db_subnet_group_name = aws_db_subnet_group.aurora.name
  publicly_accessible  = false
  tags                 = local.tags
}

# --- RDS Proxy (ha_profile only): transparent failover + connection pooling ---------------------------
# The app connects to the PROXY endpoint (chamber RDS_ADDRESS). On an Aurora failover the proxy holds the
# client connections and repoints to the promoted writer, so the app reconnects WITHOUT a visible blip --
# the "seamless database failover" half of the HA story. Absent on lean envs (count 0 when ha_profile empty),
# so dev/staging/sandbox/prod are unchanged. The proxy authenticates to Aurora with the RDS-managed master
# secret; clients authenticate to the proxy with the same DB creds. It sits in the VPC with the Aurora SG
# (3306 from the VPC CIDR), so app pods reach the proxy and the proxy reaches Aurora, all in-VPC.
resource "aws_iam_role" "rds_proxy" {
  count = local.ha ? 1 : 0
  name  = "${local.name}-rds-proxy"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "rds.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
  tags = local.tags
}

resource "aws_iam_role_policy" "rds_proxy" {
  count = local.ha ? 1 : 0
  name  = "read-master-secret"
  role  = aws_iam_role.rds_proxy[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
        Resource = aws_rds_cluster.aurora.master_user_secret[0].secret_arn
      },
      {
        Effect    = "Allow"
        Action    = ["kms:Decrypt"]
        Resource  = "*"
        Condition = { StringEquals = { "kms:ViaService" = "secretsmanager.${var.region}.amazonaws.com" } }
      },
    ]
  })
}

resource "aws_db_proxy" "aurora" {
  count                  = local.ha ? 1 : 0
  name                   = "${local.name}-proxy"
  engine_family          = "MYSQL"
  role_arn               = aws_iam_role.rds_proxy[0].arn
  vpc_subnet_ids         = data.aws_subnets.private.ids
  vpc_security_group_ids = [aws_security_group.aurora.id]
  require_tls            = false # in-VPC + SG-restricted; the app connects without TLS (matches Aurora/Redis)
  idle_client_timeout    = 1800
  auth {
    auth_scheme = "SECRETS"
    secret_arn  = aws_rds_cluster.aurora.master_user_secret[0].secret_arn
    iam_auth    = "DISABLED"
  }
  tags = local.tags
}

resource "aws_db_proxy_default_target_group" "aurora" {
  count         = local.ha ? 1 : 0
  db_proxy_name = aws_db_proxy.aurora[0].name
  connection_pool_config {
    max_connections_percent      = 100
    max_idle_connections_percent = 50
    connection_borrow_timeout    = 120
  }
}

resource "aws_db_proxy_target" "aurora" {
  count                 = local.ha ? 1 : 0
  db_proxy_name         = aws_db_proxy.aurora[0].name
  target_group_name     = aws_db_proxy_default_target_group.aurora[0].name
  db_cluster_identifier = aws_rds_cluster.aurora.id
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
  # HA: 2 nodes across AZs with automatic failover; lean: single node, no failover (unchanged).
  num_cache_clusters = local.ha ? 2 : 1
  port               = 6379

  subnet_group_name          = aws_elasticache_subnet_group.redis.name
  security_group_ids         = [aws_security_group.redis.id]
  at_rest_encryption_enabled = true
  transit_encryption_enabled = false # in-VPC + SG-restricted; app connects without TLS
  automatic_failover_enabled = local.ha
  multi_az_enabled           = local.ha

  apply_immediately = true
  tags              = local.tags
}

# =============================================================================
# OpenSearch (taxon heatmap ES) -- VPC-attached, in the foundation's private subnets.
#
# Matches the legacy/dev heatmap domains (OpenSearch_2.7) for app + snapshot-restore compatibility. The
# INDEX DATA is loaded separately (a data-seed step: snapshot-restore from a legacy/dev domain, or
# reindex from Aurora's taxon_lineages) -- this stack just stands up the domain. Single-node by default
# (lean rehearsal); set opensearch_instance_count > 1 for a zone-aware multi-node domain.
# =============================================================================
resource "aws_security_group" "opensearch" {
  count       = var.opensearch_enabled && var.manage_opensearch ? 1 : 0
  name        = "${local.name}-opensearch"
  description = "OpenSearch HTTPS access from within the VPC"
  vpc_id      = data.aws_vpc.this.id
  ingress {
    description = "HTTPS from the VPC (app pods + VPC-attached lambdas)"
    from_port   = 443
    to_port     = 443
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

resource "aws_opensearch_domain" "heatmap" {
  count          = var.opensearch_enabled && var.manage_opensearch ? 1 : 0
  domain_name    = "${local.name}-heatmap-es" # seqtoid-sandbox-heatmap-es
  engine_version = var.opensearch_engine_version

  cluster_config {
    instance_type          = var.opensearch_instance_type
    instance_count         = var.opensearch_instance_count
    zone_awareness_enabled = var.opensearch_instance_count > 1
  }

  ebs_options {
    ebs_enabled = true
    volume_size = var.opensearch_volume_gb
    volume_type = "gp3"
  }

  # Single-node -> one private subnet; multi-node zone-aware -> two.
  vpc_options {
    subnet_ids         = slice(data.aws_subnets.private.ids, 0, var.opensearch_instance_count > 1 ? 2 : 1)
    security_group_ids = [aws_security_group.opensearch[0].id]
  }

  encrypt_at_rest {
    enabled    = true
    kms_key_id = data.aws_kms_key.app.arn
  }
  node_to_node_encryption { enabled = true }
  domain_endpoint_options {
    enforce_https       = true
    tls_security_policy = "Policy-Min-TLS-1-2-2019-07"
  }

  # OPEN access policy (Principal "*"), exactly like the legacy + dev heatmap domains: the app connects
  # with a PLAIN, UNSIGNED Elasticsearch client (app/helpers/elasticsearch_query_helper.rb), so an
  # IAM-principal policy would 403 every request. The VPC + SG (443 from the VPC CIDR only) ARE the
  # security boundary here -- nothing outside the VPC can reach the domain. (checkov CKV_AWS_* will flag
  # the open policy; it is the required pattern for a VPC domain with unsigned clients -- baseline it.)
  access_policies = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = "*" }
      Action    = "es:*"
      Resource  = "arn:${local.partition}:es:${var.region}:${local.account_id}:domain/${local.name}-heatmap-es/*"
    }]
  })

  tags = local.tags
}
