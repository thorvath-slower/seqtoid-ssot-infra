# =============================================================================
# alignment_fanout.tf -- the non-host-alignment (diamond / minimap2) fan-out Batch layer.
#
# The short-read-mngs NonHostAlignment stage does NOT run diamond/minimap2 on the swipe main queue.
# Instead idseq_utils/batch_run_helpers.py:_run_chunk shards the query against NT/NR chunks and submits
# each chunk as its OWN Batch job to a per-aligner queue named:
#     idseq-<DEPLOYMENT_ENVIRONMENT>-<aligner>-<SPOT|EC2>-normal
# using job definition idseq-swipe-<env>-main (swipe's, container image overridden to <aligner>:<ver>).
# swipe builds none of this -- it is a separate compute layer (in the legacy account it exists only as
# leftover idseq-dev-* resources). This file stands up the sandbox-owned equivalent so the pipeline is
# self-contained: 2 compute environments (spot + on-demand) on big-memory r5d/r5dn instances, and the 4
# queues the code addresses. It REUSES swipe's batch scaffolding (instance profile, spot-fleet + service
# roles, security group, AMI, and the NVMe-scratch launch-template user data) rather than duplicating it,
# so the aligner hosts are set up identically to swipe's main hosts. DEPLOYMENT_ENVIRONMENT itself is
# injected via the swipe module's extra_env_vars (see main.tf).
# =============================================================================

locals {
  # Big-memory instances: an NT/NR chunk + its query + results must fit in RAM/NVMe. Mirrors the legacy
  # idseq-dev-{diamond,minimap2} fleet exactly.
  aligner_instance_types = ["r5dn.12xlarge", "r5dn.24xlarge", "r5d.16xlarge", "r5d.24xlarge", "r5dn.16xlarge", "r5d.12xlarge"]
  aligner_max_vcpus      = 9600

  # swipe's scaffolding, by deterministic name (swipe creates these in this same apply).
  swipe_instance_profile = "${local.app_name}-batch-main"
  spot_fleet_role_arn    = "arn:${local.partition}:iam::${local.account_id}:role/${local.app_name}-batch-spot-fleet-service"
  batch_service_role_arn = "arn:${local.partition}:iam::${local.account_id}:role/${local.app_name}-batch-service"

  # The 4 queues _run_chunk addresses -> which compute environment each maps onto. The queue NAME uses the
  # literal "idseq-<deployment_environment>-" prefix the pipeline hardcodes (NOT name_prefix). For envs
  # that share an account with a live legacy idseq-<env>-* fleet (staging), deployment_environment is set
  # to a unique token so these queues (idseq-seqtoid-staging-*) never collide with the legacy idseq-staging-*.
  aligner_queues = {
    "diamond-SPOT"  = "spot"
    "diamond-EC2"   = "on_demand"
    "minimap2-SPOT" = "spot"
    "minimap2-EC2"  = "on_demand"
  }
}

# --- Reused swipe scaffolding (read by name; ordered after swipe creates them) ----------------------
data "aws_ssm_parameter" "ecs_ami" {
  name = "/aws/service/ecs/optimized-ami/amazon-linux-2/recommended/image_id"
}
data "aws_iam_instance_profile" "swipe_batch" {
  name       = local.swipe_instance_profile
  depends_on = [module.swipe]
}
data "aws_security_group" "swipe_batch" {
  filter {
    name   = "group-name"
    values = [local.app_name]
  }
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.this.id]
  }
  depends_on = [module.swipe]
}

# --- Aligner launch template: identical NVMe-scratch host setup as swipe's main hosts ---------------
# Reuse swipe's container_instance_user_data verbatim (RAID the instance-store NVMe -> mount at /mnt ->
# Docker data-root on /mnt -> full-disk self-terminate). Same base64/cloud-boothook packaging swipe uses.
# Vendored byte-identical from swipe/terraform/modules/swipe-sfn-batch-queue/container_instance_user_data
# (kept in sync with the module.swipe git-ref pin above) so the stack has no sibling-checkout dependency:
# a git-ref module source does not expose its files to file(), and reconstitute/CI both run without a
# local swipe clone. Re-copy files/container_instance_user_data when the swipe ref is bumped.
data "cloudinit_config" "aligner" {
  gzip = false
  part {
    filename     = "container_instance_user_data"
    content_type = "text/cloud-boothook; charset=\"us-ascii\""
    content      = replace(file("${path.module}/files/container_instance_user_data"), "MINIWDL_DIR", "/mnt")
  }
}
resource "aws_launch_template" "aligner" {
  # Bind the name to the user-data hash so a content change forces LT replacement (Batch pins LT versions
  # at CE creation and will not otherwise pick up changes) -- same pattern swipe uses.
  name      = "${local.name}-aligner-${substr(md5(data.cloudinit_config.aligner.rendered), 0, 12)}"
  tags      = local.tags
  user_data = data.cloudinit_config.aligner.rendered

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # IMDSv2 required (AWS-0130); hop_limit 2 keeps container IMDS access working
    http_put_response_hop_limit = 2
  }
}

# --- Two compute environments (spot + on-demand), shared by the diamond and minimap2 queues ---------
resource "aws_batch_compute_environment" "aligner" {
  for_each = {
    spot      = { cr_type = "SPOT", alloc = "SPOT_CAPACITY_OPTIMIZED" }
    on_demand = { cr_type = "EC2", alloc = "BEST_FIT" }
  }

  compute_environment_name_prefix = "${local.name}-align-${each.key}-"
  type                            = "MANAGED"
  service_role                    = local.batch_service_role_arn

  compute_resources {
    type                = each.value.cr_type
    allocation_strategy = each.value.alloc
    instance_role       = data.aws_iam_instance_profile.swipe_batch.arn
    instance_type       = local.aligner_instance_types
    image_id            = data.aws_ssm_parameter.ecs_ami.value
    security_group_ids  = [data.aws_security_group.swipe_batch.id]
    subnets             = data.aws_subnets.private.ids

    min_vcpus     = 0
    desired_vcpus = 0
    max_vcpus     = local.aligner_max_vcpus

    bid_percentage      = 100
    spot_iam_fleet_role = each.value.cr_type == "SPOT" ? local.spot_fleet_role_arn : null

    launch_template {
      launch_template_name = aws_launch_template.aligner.name
      version              = aws_launch_template.aligner.latest_version
    }

    tags = merge(local.tags, { Name = "${local.name}-align-${each.key}" })
  }

  lifecycle {
    create_before_destroy = true
    # Batch manages desired_vcpus as it scales; do not fight it on refresh.
    ignore_changes = [compute_resources[0].desired_vcpus]
  }
  depends_on = [module.swipe]
}

# --- The 4 queues _run_chunk submits to -----------------------------------------------------------
resource "aws_batch_job_queue" "aligner" {
  for_each = local.aligner_queues
  name     = "idseq-${local.deployment_environment}-${each.key}-normal"
  state    = "ENABLED"
  priority = 10
  compute_environments = [
    aws_batch_compute_environment.aligner[each.value].arn,
  ]
}
