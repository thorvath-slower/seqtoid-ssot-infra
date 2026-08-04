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
#   - the app entrypoint runs `chamber exec <chamber_service>` (secrets.chamber.service =
#     seqtoid-<env>-web), reading SSM /seqtoid-<env>-web/*. This stack does NOT write those params --
#     the chamber-seed hook (bootstrap) clones the legacy base config there + repoints infra keys; this
#     stack only GRANTS the IRSA role read on exactly that path.
# =============================================================================

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

locals {
  name          = "${var.name_prefix}-${var.environment}" # seqtoid-sandbox
  account_id    = data.aws_caller_identity.current.account_id
  partition     = data.aws_partition.current.partition
  app_namespace = coalesce(var.app_namespace, "seqtoid-${var.environment}")
  # Fresh seqtoid path (NOT the legacy idseq-<env>-web): the chart sets secrets.chamber.service to
  # match, and the chamber-seed hook clones the legacy base config into it. IRSA read is scoped here.
  chamber_service = coalesce(var.chamber_service, "${var.name_prefix}-${var.environment}-web")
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

# Kept for the IRSA ReadDbSecret grant (the app may read the RDS-managed secret directly).
data "aws_rds_cluster" "aurora" {
  cluster_identifier = local.name
}

locals {
  oidc_issuer_host  = replace(data.aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "")
  oidc_provider_arn = "arn:${local.partition}:iam::${local.account_id}:oidc-provider/${local.oidc_issuer_host}"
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
    # AWS-managed aws/s3 key (NOT the foundation CMK) -- matches dev's samples bucket. The browser/CLI
    # local upload assumes CLI_UPLOAD_ROLE_ARN with an s3-ONLY session policy (samples_helper#
    # get_upload_credentials grants no KMS), so a customer-managed key would 403 on kms:GenerateDataKey and
    # every upload fails. With the aws/s3 managed key, S3 handles the data-key transparently for any caller
    # that has s3:PutObject, so the scoped upload session works. (Still SSE-KMS -> CKV_AWS_145 passes.)
    apply_server_side_encryption_by_default {
      sse_algorithm = "aws:kms"
    }
  }
}

resource "aws_s3_bucket_versioning" "samples" {
  bucket = aws_s3_bucket.samples.id
  versioning_configuration {
    status = "Enabled"
  }
}

# S3 Transfer Acceleration: the browser local-upload path PUTs to the s3-accelerate endpoint
# (<bucket>.s3-accelerate.amazonaws.com), matching dev. If acceleration is not enabled on the bucket, that
# endpoint returns errors with NO CORS headers, so the browser reports a CORS preflight failure and every
# upload fails net::ERR_FAILED. dev's samples bucket has this Enabled.
resource "aws_s3_bucket_accelerate_configuration" "samples" {
  bucket = aws_s3_bucket.samples.id
  status = "Enabled"
}

# Browser-based direct-to-S3 uploads (the sample upload path). MUST mirror dev:
#   - expose_headers includes x-amz-checksum-sha256: the upload requests SHA256 checksums
#     (ChecksumAlgorithm.SHA256), and MULTIPART (large-file) completion reads each part's
#     x-amz-checksum-sha256 RESPONSE header -- the browser can only see it if CORS exposes it. Without it,
#     large/multipart uploads fail while small single-PUT files (only need ETag) succeed, and a retry
#     "works" only because ResumableUpload resumes the uploadId + reads part checksums server-side. This was
#     the env-staging large-file upload failure (2026-07-31).
#   - DELETE: the SDK issues AbortMultipartUpload to clean up on part failure.
#   - allowed_origins scoped to the env's own host (var.cors_allowed_origins <- reconstitute passes the
#     smoke_url); defaults to ["*"] so an env that does not pass it is unchanged.
resource "aws_s3_bucket_cors_configuration" "samples" {
  bucket = aws_s3_bucket.samples.id
  cors_rule {
    allowed_headers = ["*"]
    allowed_methods = ["PUT", "POST", "GET", "DELETE"]
    allowed_origins = [var.cors_allowed_origin]
    expose_headers  = ["ETag", "x-amz-checksum-sha256"]
  }

  # For Nextclade integration via presigned links. clades.nextstrain.org fetches the
  # presigned clade_exports/ URL from the browser (a cross-origin read), so it needs its
  # own GET grant. Mirrors dev (cypherid-web-infra .../envs/dev/db/bucket.tf); the env-host
  # rule above only covers uploads, so without this the "Send to Nextclade" export fails
  # with a CORS network error. Both the latest and v2 Nextclade Web origins are allowed.
  cors_rule {
    allowed_methods = ["GET"]
    allowed_origins = ["https://clades.nextstrain.org", "https://v2.clades.nextstrain.org"]
  }
}

# --- SFN notifications queue --------------------------------------------------
# shoryuken (in the web release) consumes pipeline SFN state-change events from here. The name matches
# what chamber-seed writes to SFN_NOTIFICATIONS_QUEUE_ARN (<name_prefix>-swipe-<env>-web-sfn-notifications-queue)
# name_prefix scopes it per env (seqtoid-swipe-staging), so it never collides with a live legacy idseq-swipe-<env>.
# and the swipe pipeline / EventBridge send to. Kept in the app tier next to the IRSA role that reads it.
resource "aws_sqs_queue" "sfn_notifications" {
  name                       = "${var.name_prefix}-swipe-${var.environment}-web-sfn-notifications-queue"
  message_retention_seconds  = 345600 # 4 days
  visibility_timeout_seconds = 300
  sqs_managed_sse_enabled    = true # SSE-SQS (AWS-managed) encryption at rest (CKV_AWS_27)
  tags                       = local.tags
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
  # The JWT signing key (scripts/token_auth.py reads <ENVIRONMENT>/czid-services-private-key from Secrets
  # Manager to mint/validate the app's identity tokens). Without this the token-auth path 500s
  # (IdentityController::TokenCreationError) and the browser local-upload flow, which needs that token,
  # fails. Name is fixed by ENVIRONMENT (= var.environment), so it resolves per env.
  statement {
    sid       = "ReadServicesPrivateKey"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = ["arn:${local.partition}:secretsmanager:${var.region}:${local.account_id}:secret:${var.environment}/czid-services-private-key-*"]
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
  # SFN notifications SQS: shoryuken polls this queue for pipeline state-change events. Without the grant
  # its validate_queues on boot fails sqs:GetQueueAttributes -> CrashLoopBackOff (was pointing at the
  # legacy idseq-swipe-dev queue it couldn't read). chamber-seed repoints SFN_NOTIFICATIONS_QUEUE_ARN here.
  statement {
    sid       = "SfnNotificationsQueue"
    effect    = "Allow"
    actions   = ["sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:SendMessage"]
    resources = [aws_sqs_queue.sfn_notifications.arn]
  }
  # Reference data (pre-built NT/NR indexes + taxon-lineage slices) -- READ ONLY, reused not rebuilt.
  # Lets taxon-load + Batch pipeline jobs pull the reference data from the existing bucket(s).
  dynamic "statement" {
    for_each = length(var.reference_bucket_names) > 0 ? [1] : []
    content {
      sid       = "ReferenceBucketsList"
      effect    = "Allow"
      actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
      resources = [for b in var.reference_bucket_names : "arn:${local.partition}:s3:::${b}"]
    }
  }
  dynamic "statement" {
    for_each = length(var.reference_bucket_names) > 0 ? [1] : []
    content {
      sid       = "ReferenceBucketsRead"
      effect    = "Allow"
      actions   = ["s3:GetObject"]
      resources = [for b in var.reference_bucket_names : "arn:${local.partition}:s3:::${b}/*"]
    }
  }
  # S3 bulk-import SOURCE buckets: the samples_controller#bulk_import flow lists a user-provided S3 path
  # with the web pod's OWN role (samples_helper S3_CLIENT_LOCAL), so the role must be able to read the
  # import-source buckets or the listing AccessDenies and the UI shows a generic "no valid samples". Mirrors
  # dev's seqtoid-web-dev-app grant (which allowlists seqtoid-sandbox etc.), which is why S3 import works on
  # dev. Cross-account buckets ALSO need a bucket policy granting this account (e.g. seqtoid-sandbox).
  dynamic "statement" {
    for_each = length(var.import_source_bucket_names) > 0 ? [1] : []
    content {
      sid       = "ImportSourceBucketsList"
      effect    = "Allow"
      actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
      resources = [for b in var.import_source_bucket_names : "arn:${local.partition}:s3:::${b}"]
    }
  }
  dynamic "statement" {
    for_each = length(var.import_source_bucket_names) > 0 ? [1] : []
    content {
      sid       = "ImportSourceBucketsRead"
      effect    = "Allow"
      actions   = ["s3:GetObject", "s3:GetObjectTagging"]
      resources = [for b in var.import_source_bucket_names : "arn:${local.partition}:s3:::${b}/*"]
    }
  }
  # Lambda invoke: the app invokes the taxon-indexing concurrency-manager (IndexTaxons -> heatmap) + other
  # helper lambdas. Without this the role AccessDenies lambda:InvokeFunction (IndexTaxons dead-letters).
  # Mirrors dev's seqtoid-web-dev-app grant (function:* in this account+region).
  statement {
    sid       = "InvokeAccountLambdas"
    effect    = "Allow"
    actions   = ["lambda:InvokeFunction"]
    resources = ["arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:*"]
  }
  # Step Functions: dispatch + track pipeline runs. The real state-machine ARNs live in
  # workflow-infra and may not exist during a lean rehearsal; scope to the account's SFNs for now.
  statement {
    sid       = "StepFunctionsDispatch"
    effect    = "Allow"
    actions   = ["states:StartExecution", "states:StopExecution", "states:DescribeExecution", "states:GetExecutionHistory", "states:DescribeStateMachine", "states:ListExecutions"]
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
  # Local/CLI sample upload: samples_helper#get_upload_credentials has THIS role assume the env's own
  # upload role (CLI_UPLOAD_ROLE_ARN) to mint scoped, time-limited S3 upload creds for the browser. Without
  # this the upload-credentials endpoint 500s ("not authorized to perform sts:AssumeRole") -> uploads fail.
  statement {
    sid       = "AssumeUploadRole"
    effect    = "Allow"
    actions   = ["sts:AssumeRole"]
    resources = [aws_iam_role.upload.arn]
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
# Upload role -- the env's OWN scoped role for browser/CLI local sample uploads. The web IRSA role assumes
# it (with a further per-file inline policy, see samples_helper#get_upload_credentials) to hand the browser
# short-lived S3 creds. Isolated per env (${name_prefix}-upload-${env}) so it never collides with / depends
# on a live legacy idseq-upload-<env> (the chamber-seed hook points CLI_UPLOAD_ROLE_ARN here).
# =============================================================================
data "aws_iam_policy_document" "upload_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    effect  = "Allow"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.app.arn]
    }
  }
}

resource "aws_iam_role" "upload" {
  name                 = "${var.name_prefix}-upload-${var.environment}" # seqtoid-upload-staging
  assume_role_policy   = data.aws_iam_policy_document.upload_assume.json
  max_session_duration = 3600
  tags                 = local.tags
}

data "aws_iam_policy_document" "upload_perms" {
  # The actions the browser session needs, matched to get_upload_credentials' inline policy so the assumed
  # session (role policy INTERSECT the passed inline policy) actually grants them. The inline policy narrows
  # the resource to the specific input-file keys; this role allows the whole samples bucket.
  statement {
    sid       = "SampleUploadObjects"
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:CreateMultipartUpload", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
    resources = ["${aws_s3_bucket.samples.arn}/*"]
  }
  # SSE-KMS: the samples bucket is encrypted with the foundation app key; a PUT needs GenerateDataKey.
  statement {
    sid       = "SampleUploadKms"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
    resources = [data.aws_kms_key.app.arn]
  }
}

resource "aws_iam_role_policy" "upload" {
  name   = "upload"
  role   = aws_iam_role.upload.id
  policy = data.aws_iam_policy_document.upload_perms.json
}

# =============================================================================
# Chamber (SSM) runtime config -- /<chamber_service>/* -- is NOT written here.
# The app needs a COMPLETE ~33-key config (secret_key_base, DB_*, ES, S3, API keys, ...), not just the
# infra pointers this stack knows. It is seeded by the env's chamber-seed hook (bootstrap stage), which
# clones the legacy base chamber to the fresh seqtoid path and repoints the infra keys to the resources
# provision built. This stack only grants the IRSA role READ on /<chamber_service>/* (see perms above).
# (Terraform is a poor fit for cloning N pre-existing mixed-type params; the hook owns that.)
# =============================================================================
