# =============================================================================
# workflows/main.tf -- the pipeline compute (Step Functions + AWS Batch) via the SWIPE engine.
#
# Invokes the portable `swipe` module DIRECTLY (the same engine cypherid-workflow-infra deploys),
# parameterized for this env: foundation VPC/subnets as network_info, the env's S3 buckets as the
# workspace, lean Batch sizing (spot floor 0 -> ~free when idle). Starts with the short-read-mngs
# (metagenomics) state machine; swipe always also creates a generic single-WDL machine that covers
# consensus-genome / AMR / long-read. index-generation is deliberately OUT (separate workstream).
#
# Reads the foundation (VPC / private subnets / KMS) by NAME via data sources -- same coupling-free
# pattern as data/ and app/. The pipeline REUSES the pre-built NT/NR + taxon reference data in S3
# (read-only) rather than rebuilding it -- no multi-hour index-generation.
# =============================================================================

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  name = "${var.name_prefix}-${var.environment}" # seqtoid-sandbox
  # The pipeline's deployment-environment identity (see variables.tf). Blank -> environment (unchanged
  # for dev/sandbox); a unique token (e.g. seqtoid-staging) isolates from a live legacy idseq-swipe-<env>
  # in the same account. idseq_utils/_run_chunk hardcodes the aligner job def + queue names off this.
  deployment_environment = var.deployment_environment != "" ? var.deployment_environment : var.environment
  # swipe asset namespace. The idseq-swipe- prefix is REQUIRED (idseq_utils builds the aligner job def as
  # f"idseq-swipe-{DEPLOYMENT_ENVIRONMENT}-main"); isolation is via deployment_environment, not a rename.
  # Must match the app's Chamber SWIPE_APP_NAME so db:seed's SFN ARNs point at these state machines.
  app_name   = coalesce(var.swipe_app_name, "idseq-swipe-${local.deployment_environment}")
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  # The FOUNDATION this pipeline reads (VPC / private subnets / app KMS / samples bucket) may differ from
  # the pipeline's own name: a disposable chaos copy (environment=sandbox-chaos) REUSES the sandbox
  # foundation (foundation_env=sandbox) while naming its own SFN/Batch/queues/buckets *-chaos-*. Default
  # foundation_env="" -> the pipeline's own env (unchanged for the normal sandbox pipeline).
  foundation_env  = var.foundation_env != "" ? var.foundation_env : var.environment
  foundation_name = "${var.name_prefix}-${local.foundation_env}" # seqtoid-sandbox (shared foundation)
  # The app stack's samples bucket (in the shared foundation) + this stack's workflows bucket = workspace.
  samples_bucket = "${local.foundation_name}-samples"
  # A disposable pipeline-chaos copy is a variable flip: environment=sandbox-chaos -> idseq-swipe-
  # sandbox-chaos-* SFN/Batch/queues, tagged seqtoid.io/chaos-sandbox=true. The P-series chaos guard
  # (deploy/chaos/pipeline-sandbox) refuses to fault any resource that is not both named *-chaos-* AND
  # carrying this tag, so the real idseq-swipe-sandbox-* pipeline can never be selected. The tag is
  # present ONLY when the env name contains "chaos" -> the normal sandbox pipeline is never tagged.
  tags = merge({
    Environment = var.environment
    ManagedBy   = "terraform"
    Foundation  = "workflows"
    }, strcontains(var.environment, "chaos") ? {
    "seqtoid.io/chaos-sandbox" = "true"
  } : {})
}

data "aws_vpc" "this" {
  tags = { Name = "${local.foundation_name}-vpc" }
}
data "aws_subnets" "private" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.this.id]
  }
  tags = { "kubernetes.io/role/internal-elb" = "1" }
}
data "aws_kms_key" "app" {
  key_id = "alias/${local.foundation_name}-app"
}

# --- Workflows bucket: WDLs + pipeline inputs/outputs/logs --------------------
resource "aws_s3_bucket" "workflows" {
  bucket        = "${local.name}-workflows"
  force_destroy = true # rehearsal: reconstitute must be able to tear it down
  tags          = local.tags
}
resource "aws_s3_bucket_public_access_block" "workflows" {
  bucket                  = aws_s3_bucket.workflows.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_server_side_encryption_configuration" "workflows" {
  bucket = aws_s3_bucket.workflows.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = data.aws_kms_key.app.arn
    }
    bucket_key_enabled = true
  }
}

# --- Extra IAM for the Batch jobs (swipe grants RW on the workspace prefixes itself; this adds the
#     reference-bucket READ + SSM/Chamber read the pipeline needs) --------------------------------
data "aws_iam_policy_document" "batch_job" {
  dynamic "statement" {
    for_each = length(var.reference_bucket_names) > 0 ? [1] : []
    content {
      sid    = "ReferenceRead"
      effect = "Allow"
      # s3:GetObject* (not bare s3:GetObject): the pipeline's downloader (s3parcp) calls
      # s3:GetObjectAttributes to size objects for parallel multipart download -- a DISTINCT IAM action.
      # bare GetObject 403s every reference download. The wildcard mirrors what swipe grants on the
      # workspace buckets (s3:GetObject*), which is why sample downloads worked but reference ones did not.
      actions = ["s3:GetObject*", "s3:ListBucket", "s3:GetBucketLocation"]
      resources = concat(
        [for b in var.reference_bucket_names : "arn:${local.partition}:s3:::${b}"],
        [for b in var.reference_bucket_names : "arn:${local.partition}:s3:::${b}/*"],
      )
    }
  }
  statement {
    sid       = "ChamberRead"
    effect    = "Allow"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
    resources = ["arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/${local.foundation_name}-web", "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/${local.foundation_name}-web/*"]
  }
  statement {
    sid       = "DecryptAppKey"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [data.aws_kms_key.app.arn]
  }
  # Non-host-alignment fan-out: the RunAlignment container (running AS this batch job role) uses
  # idseq_utils to submit_job() each diamond/minimap2 chunk to the aligner queues (alignment_fanout.tf)
  # with the idseq-swipe-<env>-main job definition, then describe_jobs() to poll them. Without SubmitJob
  # the alignment stage fails AccessDenied at the first chunk submit.
  statement {
    sid     = "AlignmentFanoutSubmit"
    effect  = "Allow"
    actions = ["batch:SubmitJob"]
    resources = [
      "arn:${local.partition}:batch:${var.region}:${local.account_id}:job-definition/${local.app_name}-main",
      "arn:${local.partition}:batch:${var.region}:${local.account_id}:job-definition/${local.app_name}-main:*",
      "arn:${local.partition}:batch:${var.region}:${local.account_id}:job-queue/idseq-${local.deployment_environment}-diamond-*",
      "arn:${local.partition}:batch:${var.region}:${local.account_id}:job-queue/idseq-${local.deployment_environment}-minimap2-*",
    ]
  }
  statement {
    # DescribeJobs/TerminateJob/ListJobs do not support resource-level scoping in IAM.
    sid       = "AlignmentFanoutPoll"
    effect    = "Allow"
    actions   = ["batch:DescribeJobs", "batch:TerminateJob", "batch:ListJobs"]
    resources = ["*"]
  }
}
resource "aws_iam_policy" "batch_job" {
  # NOT "${app_name}-batch-job": the swipe module already creates a policy by THAT name
  # (module.swipe...batch_job.aws_iam_policy.swipe_batch_main_job) -> EntityAlreadyExists collision.
  # This is our EXTRA policy (reference-bucket + Chamber read), attached alongside via job_policy_arns.
  name   = "${local.app_name}-refs"
  policy = data.aws_iam_policy_document.batch_job.json
  tags   = local.tags
}

# --- KMS decrypt for the swipe sfn-io-helper LAMBDAS -------------------------------------------------
# The samples + workflows buckets are SSE-KMS'd with the foundation app CMK (data.aws_kms_key.app).
# swipe grants its lambda roles S3 access to the workspace but knows nothing of this external CMK, so
# preprocess_input's very first GetObject (stage_io_map.json) fails kms:Decrypt AccessDenied. The batch
# JOB role already gets this via job_policy_arns (the -refs policy's DecryptAppKey stmt); the LAMBDA roles
# do not, so we grant them here directly. Identity-based (not just a key-policy grant) because that is
# what the deny asks for and it is unambiguous. Roles are swipe-created -> depends_on module.swipe.
locals {
  # sfn-io-helper lambda roles that read/write the KMS-encrypted workspace (swipe names them <app_name>-<fn>).
  swipe_lambda_fns = [
    "preprocess_input", "process_stage_output", "handle_success", "handle_failure",
    "process_batch_event", "process_sfn_event", "report_metrics",
  ]
}
data "aws_iam_policy_document" "swipe_lambda_kms" {
  statement {
    sid       = "DecryptAppKey"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey", "kms:Encrypt", "kms:DescribeKey"]
    resources = [data.aws_kms_key.app.arn]
  }
}
resource "aws_iam_role_policy" "swipe_lambda_kms" {
  for_each   = toset(local.swipe_lambda_fns)
  name       = "app-kms"
  role       = "${local.app_name}-${each.key}"
  policy     = data.aws_iam_policy_document.swipe_lambda_kms.json
  depends_on = [module.swipe]
}

# =============================================================================
# SWIPE: Step Functions + Batch compute for the pipelines.
# =============================================================================
module "swipe" {
  # The SWIPE fork, pinned to the in-house release IT-ARS/swipe by COMMIT SHA (checkov CKV_TF_1 +
  # the fork-pin-by-SHA doctrine require an immutable hash, not a moving tag). Base is tag v1.4.9-ucsf.5
  # (env-prefixed EventBridge rules so a multi-env teardown no longer collides on report_metrics); this
  # SHA adds ecr_repository_name so a swipe deployment sharing an account with a live legacy one does not
  # collide on the account-global 'swipe' ECR repo. A git ref (not a sibling checkout) makes
  # `terraform init` self-contained. Bump both the SHA and this note together when a new tag is cut.
  source = "github.com/IT-Academic-Research-Services/swipe?ref=3cc6a66f66ec51453281eb41536579c304a09409"

  app_name = local.app_name
  tags     = local.tags

  # Isolated engine-image ECR repo (default is the account-global 'swipe'). This env shares the staging
  # account with Jay's live czid-staging, which already owns 'swipe' -> give ours its own repo so we
  # neither collide on creation nor co-own a force_delete=true repo across two states. Our v1.4.9-ucsf.5
  # engine image is published to this repo (see the build step / RELEASE notes).
  ecr_repository_name = local.app_name

  # DEPLOYMENT_ENVIRONMENT drives the non-host-alignment fan-out: idseq_utils/_run_chunk reads it to
  # build the aligner chunk-job queue names (idseq-<DE>-{diamond,minimap2}-{SPOT,EC2}-normal, created in
  # alignment_fanout.tf) AND the aligner job definition (f"idseq-swipe-{DE}-main" == this module's
  # app_name-main). swipe sets it on the batch job definition AND appends it to WDL_PASSTHRU_ENVVARS so
  # miniwdl forwards it into the RunAlignment task container. Without it the alignment stage KeyErrors.
  # local.deployment_environment (not var.environment) so a unique token isolates the fan-out per env.
  extra_env_vars = {
    DEPLOYMENT_ENVIRONMENT = local.deployment_environment
    # Repoint the alignment fan-out's aligner-WDL fetch (idseq_utils) off the hardcoded upstream
    # idseq-workflows bucket (cross-account, 403) onto THIS env's own workflows bucket, where
    # upload-wdls.sh places diamond/minimap2 WDLs. Read by the patched batch_run_helpers.py.
    WDL_WORKFLOW_BUCKET = aws_s3_bucket.workflows.bucket
  }

  network_info = {
    vpc_id           = data.aws_vpc.this.id
    batch_subnet_ids = data.aws_subnets.private.ids
  }

  # Lean rehearsal sizing (spot floor 0 -> scale to zero when idle).
  use_spot                 = true
  spot_min_vcpus           = var.spot_min_vcpus
  spot_max_vcpus           = var.spot_max_vcpus
  on_demand_min_vcpus      = 0
  on_demand_max_vcpus      = var.on_demand_max_vcpus
  batch_ec2_instance_types = var.batch_ec2_instance_types

  # Workspace (RW granted by swipe) + WDL store; plus the reference-read/Chamber policy and ECR read.
  workspace_s3_prefixes  = [local.samples_bucket, aws_s3_bucket.workflows.bucket]
  wdl_workflow_s3_prefix = aws_s3_bucket.workflows.bucket
  job_policy_arns = [
    aws_iam_policy.batch_job.arn,
    "arn:${local.partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
  ]
  call_cache = true

  # Required by the pinned swipe module (no default): strict-fullmatch regexes for intermediate files the
  # sfn-io-helper deletes at the end of a Step Function run. Empty for this rehearsal env -- no extra
  # cleanup, so all intermediates are retained (simpler + debuggable; a small storage cost). Set the real
  # regex list here for prod-grade storage hygiene.
  restricted_files = []

  # short-read-mngs (metagenomics) multi-stage machine. index-generation is OUT (separate workstream).
  sfn_template_files = {
    "short-read-mngs" = {
      path                = "${path.module}/sfn_templates/short-read-mngs.yml"
      extra_template_vars = {}
    }
  }

  # Per-stage sizing for short-read-mngs (mirrors cypherid-workflow-infra; real full-size samples need
  # these big-memory r5d instances -- lower only for tiny test inputs).
  stage_memory_defaults = {
    Run : { spot = 128000, on_demand = 256000 },
    HostFilter : { spot = 128000, on_demand = 256000 },
    NonHostAlignment : { spot = 128000, on_demand = 256000 },
    Postprocess : { spot = 128000, on_demand = 256000 },
    Experimental : { spot = 128000, on_demand = 256000 },
  }
  stage_vcpu_defaults = {
    Run : { spot = 2, on_demand = 2 },
    HostFilter : { spot = 2, on_demand = 2 },
    NonHostAlignment : { spot = 2, on_demand = 2 },
    Postprocess : { spot = 2, on_demand = 2 },
    Experimental : { spot = 2, on_demand = 2 },
  }
}
