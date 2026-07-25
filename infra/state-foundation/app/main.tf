# =============================================================================
# app/main.tf -- the seqtoid-web application layer: IRSA identity, its S3 samples bucket, and the
# Chamber (SSM) runtime config the app reads. This is the AWS-native half of the app; the workloads
# themselves are deployed by Argo (the reconstitute bootstrap stage) from the seqtoid-web chart.
#
# Like data/, it reads the foundation + data layer by NAME via data sources (no remote_state / no
# state_bucket coupling), so env-reconstitute drives it with just name_prefix + environment.
#
# THE CONTRACT WITH THE CHART (seqtoid-web/deploy/charts/seqtoid-web):
#   - serviceAccount.roleArn  = this role's ARN (seqtoid-web-<env>); the SA lives in namespace
#     seqtoid-<env> and is annotated eks.amazonaws.com/role-arn.
#   - the app entrypoint runs `chamber exec idseq-<env>-web`, i.e. it reads SSM /idseq-<env>-web/* --
#     this stack writes the DB / Redis / bucket config there, and the role is granted read on exactly
#     that path.
#   - SAMPLES_BUCKET_NAME (written to Chamber) wins over the chart's computed default at runtime.
# =============================================================================

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

locals {
  name            = "${var.name_prefix}-${var.environment}" # seqtoid-sandbox
  account_id      = data.aws_caller_identity.current.account_id
  partition       = data.aws_partition.current.partition
  app_namespace   = coalesce(var.app_namespace, "seqtoid-${var.environment}")
  chamber_service = coalesce(var.chamber_service, "idseq-${var.environment}-web")
  chamber_prefix  = "/${local.chamber_service}"
  irsa_role_name  = "${var.name_prefix}-web-${var.environment}" # seqtoid-web-sandbox
  samples_bucket  = "${var.name_prefix}-${var.environment}-samples"

  # SA subject: exact when a name is given, else a StringLike suffix match within the app namespace
  # (the chart's fullname carries an unsettled project prefix -- czid vs seqtoid). The namespace is
  # env-owned, so the suffix match stays scoped to this app's identities.
  sa_sub_test  = var.service_account_name == "" ? "StringLike" : "StringEquals"
  sa_sub_value = var.service_account_name == "" ? "system:serviceaccount:${local.app_namespace}:*seqtoid-web" : "system:serviceaccount:${local.app_namespace}:${var.service_account_name}"

  tags = merge({
    Environment = var.environment
    ManagedBy   = "terraform"
    Foundation  = "app"
  }, var.extra_tags)
}

# --- Foundation + data-layer lookups -----------------------------------------
data "aws_eks_cluster" "this" {
  name = local.name
}

data "aws_kms_key" "app" {
  key_id = "alias/${local.name}-app"
}

data "aws_rds_cluster" "aurora" {
  cluster_identifier = local.name
}

data "aws_elasticache_replication_group" "redis" {
  replication_group_id = "${local.name}-redis"
}

# The RDS-managed master password (data stack set manage_master_user_password = true). Read here to
# bridge it into Chamber, which is how the app expects the DB password today. This DUPLICATES the
# secret into SSM (both KMS-encrypted); External Secrets Operator is the eventual replacement (#325).
data "aws_secretsmanager_secret_version" "db" {
  secret_id = data.aws_rds_cluster.aurora.master_user_secret[0].secret_arn
}

locals {
  oidc_issuer_host  = replace(data.aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "")
  oidc_provider_arn = "arn:${local.partition}:iam::${local.account_id}:oidc-provider/${local.oidc_issuer_host}"
  db_creds          = jsondecode(data.aws_secretsmanager_secret_version.db.secret_string)
}

# =============================================================================
# S3 samples bucket -- uploads + pipeline inputs/outputs for this env.
# =============================================================================
resource "aws_s3_bucket" "samples" {
  bucket = local.samples_bucket
  # Rehearsal env: allow teardown to remove a non-empty bucket (env-reconstitute must be able to
  # destroy + rebuild). A long-lived env would set this false.
  force_destroy = true
  tags          = local.tags
}

resource "aws_s3_bucket_public_access_block" "samples" {
  bucket                  = aws_s3_bucket.samples.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "samples" {
  bucket = aws_s3_bucket.samples.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = data.aws_kms_key.app.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_versioning" "samples" {
  bucket = aws_s3_bucket.samples.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Browser-based direct-to-S3 uploads (the sample upload path). Permissive for the rehearsal; the
# real allowed origins are the app's own hosts -- tighten to var.ingress host when it is final.
resource "aws_s3_bucket_cors_configuration" "samples" {
  bucket = aws_s3_bucket.samples.id
  cors_rule {
    allowed_headers = ["*"]
    allowed_methods = ["GET", "PUT", "POST", "HEAD"]
    allowed_origins = ["*"]
    expose_headers  = ["ETag"]
    max_age_seconds = 3000
  }
}

# =============================================================================
# IRSA role -- the pod identity that replaces the ECS web task role.
# =============================================================================
data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    effect  = "Allow"
    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }
    condition {
      test     = local.sa_sub_test
      variable = "${local.oidc_issuer_host}:sub"
      values   = [local.sa_sub_value]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "perms" {
  # Chamber: read only this service's parameter subtree.
  statement {
    sid       = "ChamberRead"
    effect    = "Allow"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath", "ssm:DescribeParameters"]
    resources = ["arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter${local.chamber_prefix}", "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter${local.chamber_prefix}/*"]
  }
  # The RDS-managed master secret (in case the app reads it directly rather than via Chamber).
  statement {
    sid       = "ReadDbSecret"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [data.aws_rds_cluster.aurora.master_user_secret[0].secret_arn]
  }
  # Decrypt SecureString params + the S3 SSE key (both the shared foundation app key).
  statement {
    sid       = "DecryptAppKey"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:DescribeKey", "kms:GenerateDataKey"]
    resources = [data.aws_kms_key.app.arn]
  }
  # S3: the env's samples bucket (list + object CRUD, incl. multipart for large uploads).
  statement {
    sid       = "SamplesBucketList"
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.samples.arn]
  }
  statement {
    sid       = "SamplesObjectCrud"
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
    resources = ["${aws_s3_bucket.samples.arn}/*"]
  }
  # Step Functions: dispatch + track pipeline runs. The real state-machine ARNs live in
  # workflow-infra and may not exist during a lean rehearsal; scope to the account's SFNs for now.
  statement {
    sid       = "StepFunctionsDispatch"
    effect    = "Allow"
    actions   = ["states:StartExecution", "states:StopExecution", "states:DescribeExecution", "states:DescribeStateMachine", "states:ListExecutions"]
    resources = ["arn:${local.partition}:states:${var.region}:${local.account_id}:stateMachine:*", "arn:${local.partition}:states:${var.region}:${local.account_id}:execution:*:*"]
  }
  # Batch: the pipeline compute backend.
  statement {
    sid       = "BatchDispatch"
    effect    = "Allow"
    actions   = ["batch:SubmitJob", "batch:DescribeJobs", "batch:TerminateJob", "batch:ListJobs"]
    resources = ["*"]
  }
  # SES: user + admin notification email.
  statement {
    sid       = "SendEmail"
    effect    = "Allow"
    actions   = ["ses:SendEmail", "ses:SendRawEmail"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "app" {
  name               = local.irsa_role_name
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy" "app" {
  name   = "app"
  role   = aws_iam_role.app.id
  policy = data.aws_iam_policy_document.perms.json
}

# =============================================================================
# Chamber (SSM) runtime config -- /idseq-<env>-web/*
# The core connection wiring the app needs to boot + migrate. The FULL key inventory (mail, Auth0,
# feature flags, ...) is reconciled against the app's config + the legacy Chamber dump when the app
# is wired live; these are the ones the data layer newly provides.
# =============================================================================
locals {
  plain_params = {
    "RDS_ADDRESS"         = data.aws_rds_cluster.aurora.endpoint
    "RDS_READER_ADDRESS"  = data.aws_rds_cluster.aurora.reader_endpoint
    "DB_NAME"             = var.db_name
    "DB_USERNAME"         = var.db_username
    "SAMPLES_BUCKET_NAME" = aws_s3_bucket.samples.bucket
    "REDISCLOUD_URL"      = "redis://${data.aws_elasticache_replication_group.redis.primary_endpoint_address}:6379"
    "AWS_ACCOUNT_ID"      = local.account_id
    "AWS_REGION"          = var.region
  }
}

resource "aws_ssm_parameter" "plain" {
  for_each = local.plain_params
  name     = "${local.chamber_prefix}/${each.key}"
  type     = "String"
  value    = each.value
  tags     = local.tags
}

resource "aws_ssm_parameter" "db_password" {
  name   = "${local.chamber_prefix}/DB_PASSWORD"
  type   = "SecureString"
  key_id = data.aws_kms_key.app.arn
  value  = local.db_creds["password"]
  tags   = local.tags
}
