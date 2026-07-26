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
  # swipe asset namespace -- MUST match db:seed's hardcoded idseq-swipe-<env> (see variables.tf).
  app_name   = coalesce(var.swipe_app_name, "idseq-swipe-${var.environment}")
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  # The app stack's samples bucket + this stack's workflows bucket are the pipeline workspace.
  samples_bucket = "${local.name}-samples"
  tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
    Foundation  = "workflows"
  }
}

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
      sid     = "ReferenceRead"
      effect  = "Allow"
      actions = ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"]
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
    resources = ["arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/${var.name_prefix}-${var.environment}-web", "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/${var.name_prefix}-${var.environment}-web/*"]
  }
  statement {
    sid       = "DecryptAppKey"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [data.aws_kms_key.app.arn]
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

# =============================================================================
# SWIPE: Step Functions + Batch compute for the pipelines.
# =============================================================================
module "swipe" {
  # The vendored SWIPE fork (same engine cypherid-workflow-infra pins at v1.4.9-ucsf.4). Local path so
  # init is offline + no cross-repo auth; pin to the tagged fork for a reproducible CI build.
  source = "../../../../swipe"

  app_name = local.app_name
  tags     = local.tags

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
