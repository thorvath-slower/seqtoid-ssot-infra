# =============================================================================
# search/main.tf -- the OpenSearch taxon-heatmap domain (split out of the `data` stack).
#
# Lives in the reconstitute PERSISTENT tier: in the fast/mode-B path this stack is NOT torn down, so the
# domain and its ~2.55M-doc index survive an ephemeral data/app/workflows re-spin -- the ~15m domain
# creation and the ES re-index both drop off the critical path (the app's taxon-load ES-rebuild guard sees
# the index in-sync with the restored DB and skips). VPC-attached; reads the foundation VPC / private
# subnets / app KMS key by NAME via data sources (same coupling-free pattern as data/), so it pairs with
# `foundation` in the persistent tier. No app change: chamber-seed resolves ES_ADDRESS by domain name.
#
# The domain + its SG were migrated here from `data` via `terraform state rm` (in data) + `terraform
# import` (here) -- a 0-destroy move; the live domain was never recreated.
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
    Foundation  = "search"
  }
  # HA on iff a profile is set (prod-preview). Empty for dev/staging/sandbox/prod -> lean single-node path,
  # so every gate below evaluates to its pre-existing value (zero plan-diff for those envs).
  ha            = var.ha_profile != ""
  os_type       = local.ha ? var.opensearch_ha_instance_type : var.opensearch_instance_type
  os_count      = local.ha ? var.opensearch_ha_instance_count : var.opensearch_instance_count
  os_zone_aware = local.os_count > 1
  os_az_count   = local.os_zone_aware ? min(local.os_count, 3) : 1 # 2- or 3-AZ zone awareness
}

# --- Foundation lookups (by name; no remote_state coupling) -------------------
data "aws_vpc" "this" {
  tags = { Name = "${local.name}-vpc" }
}
data "aws_subnets" "private" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.this.id]
  }
  tags = { "kubernetes.io/role/internal-elb" = "1" }
}
data "aws_kms_key" "app" {
  key_id = "alias/${local.name}-app"
}

# --- OpenSearch (taxon heatmap ES) -- VPC-attached ----------------------------
resource "aws_security_group" "opensearch" {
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
  domain_name    = "${local.name}-heatmap-es" # seqtoid-sandbox-heatmap-es
  engine_version = var.opensearch_engine_version

  cluster_config {
    instance_type          = local.os_type
    instance_count         = local.os_count
    zone_awareness_enabled = local.os_zone_aware
    # Spread the data nodes across 2-3 AZs when zone-aware (HA); absent for the lean single-node path.
    dynamic "zone_awareness_config" {
      for_each = local.os_zone_aware ? [1] : []
      content {
        availability_zone_count = local.os_az_count
      }
    }
    # HA: a dedicated master quorum (default 3) separates cluster management from the data nodes so a data-node
    # or AZ loss cannot destabilize the cluster. Lean: no dedicated masters (unchanged).
    dedicated_master_enabled = local.ha
    dedicated_master_count   = local.ha ? var.opensearch_ha_master_count : null
    dedicated_master_type    = local.ha ? var.opensearch_ha_master_type : null
  }

  ebs_options {
    ebs_enabled = true
    volume_size = var.opensearch_volume_gb
    volume_type = "gp3"
  }

  # Lean single-node -> one private subnet; HA zone-aware -> one subnet per AZ (2-3).
  vpc_options {
    subnet_ids         = slice(data.aws_subnets.private.ids, 0, local.os_zone_aware ? local.os_az_count : 1)
    security_group_ids = [aws_security_group.opensearch.id]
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
  # with a PLAIN, UNSIGNED Elasticsearch client, so an IAM-principal policy would 403 every request. The
  # VPC + SG (443 from the VPC CIDR only) ARE the security boundary. (checkov CKV_AWS_* flags the open
  # policy; it is the required pattern for a VPC domain with unsigned clients -- baseline it.)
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

  # The domain is PERSISTENT and single-node in one subnet; aws_subnets ordering is not guaranteed, so a
  # data-source reshuffle must never trigger a destroy/recreate of a live domain carrying the index.
  lifecycle {
    ignore_changes = [vpc_options[0].subnet_ids]
  }
}
