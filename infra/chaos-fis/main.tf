# =============================================================================
# chaos-fis/main.tf -- AWS FIS infra-layer + SSM chaos for the sandbox env.
#
# The runtime-agnostic complement to Chaos Mesh. It covers what the chaos-daemon can't do cleanly on
# AL2023/containerd-2.x (per CHAOS-GAMEDAY-SANDBOX-2026-07-26.md):
#   E4  aws:ec2:terminate-instances  -- terminate one web node (nodegroup ASG re-provisions)
#   AZ  aws:ec2:terminate-instances  -- terminate ALL web nodes in one AZ (cross-AZ survival)
#   RDS aws:rds:failover-db-cluster  -- fail over the (ephemeral, seed-restorable) Aurora cluster
#   E7' aws:ssm:send-command         -- network latency via AWSFIS-Run-Network-Latency (host-level; the
#                                       clean replacement for the residue-prone HTTPChaos)
#   E5' aws:ssm:send-command         -- disk fill via AWSFIS-Run-Disk-Fill (replaces the fuse-blocked IOChaos)
#
# Self-contained role (NOT the dev chaos-fis-role module, which is terminate-only and would fail the
# AZ/RDS/SSM actions). Sandbox-scoped; targets by stable name/tag so it survives a reconstitute re-spin.
# BUILT -- inert until `aws fis start-experiment` is run. Every template has the web-5xx stop condition.
# =============================================================================

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  name       = "${var.name_prefix}-${var.environment}" # seqtoid-sandbox
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  aurora_arn = "arn:${local.partition}:rds:${var.region}:${local.account_id}:cluster:${var.aurora_cluster_id}"
  ssm_docs = [
    "arn:${local.partition}:ssm:${var.region}::document/AWSFIS-Run-Network-Latency",
    "arn:${local.partition}:ssm:${var.region}::document/AWSFIS-Run-Disk-Fill",
  ]
  tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
    Foundation  = "chaos-fis"
  }
}

# The sandbox web ALB (created out-of-band by the AWS Load Balancer Controller from the Ingress). Found
# by the LBC's tags so it re-resolves after a reconstitute re-spin.
data "aws_lb" "web" {
  tags = {
    "elbv2.k8s.aws/cluster" = local.name
    "ingress.k8s.aws/stack" = "${local.name}/czid-${var.environment}-seqtoid-web"
  }
}

# --- FIS role (self-contained; least-privilege, tag-locked) -------------------------------------------
data "aws_iam_policy_document" "assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["fis.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "perms" {
  # checkov:skip=CKV_AWS_356: Describe*/DescribeAlarms/SSM list-invocation have no IAM resource-level
  # scoping (AWS requires "*"); the mutating actions (Terminate/Failover/SendCommand) ARE scoped below.
  statement {
    sid       = "DescribeInstances"
    effect    = "Allow"
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"]
  }
  # Terminate is allowed ONLY on instances tagged for THIS nodegroup -- lockstep with every EC2
  # experiment target below. Even a misconfigured template cannot terminate a non-chaos instance.
  statement {
    sid       = "TerminateTaggedNodes"
    effect    = "Allow"
    actions   = ["ec2:TerminateInstances"]
    resources = ["arn:${local.partition}:ec2:*:*:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/${var.node_target_tag_key}"
      values   = [var.node_target_tag_value]
    }
  }
  statement {
    sid       = "FailoverAurora"
    effect    = "Allow"
    actions   = ["rds:FailoverDBCluster", "rds:DescribeDBClusters"]
    resources = [local.aurora_arn]
  }
  statement {
    sid       = "ReadStopAlarm"
    effect    = "Allow"
    actions   = ["cloudwatch:DescribeAlarms"]
    resources = ["*"]
  }
  # SSM-run faults (network latency / disk fill). SendCommand is scoped to the two AWSFIS documents +
  # instances in this nodegroup. Requires the node's SSM agent + AmazonSSMManagedInstanceCore on the node
  # role -- if absent, the SSM experiments fail at runtime (a hardening finding), not at apply.
  statement {
    sid       = "SsmSendToTaggedNodes"
    effect    = "Allow"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:${local.partition}:ec2:*:*:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/${var.node_target_tag_key}"
      values   = [var.node_target_tag_value]
    }
  }
  statement {
    sid       = "SsmSendDocuments"
    effect    = "Allow"
    actions   = ["ssm:SendCommand"]
    resources = local.ssm_docs
  }
  statement {
    sid       = "SsmTrackCommands"
    effect    = "Allow"
    actions   = ["ssm:GetCommandInvocation", "ssm:ListCommands", "ssm:ListCommandInvocations", "ssm:CancelCommand"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "fis" {
  name               = "${local.name}-chaos-fis"
  description        = "Role AWS FIS assumes for infra + SSM chaos on ${local.name}"
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = local.tags
}
resource "aws_iam_policy" "fis" {
  name   = "${local.name}-chaos-fis"
  policy = data.aws_iam_policy_document.perms.json
  tags   = local.tags
}
resource "aws_iam_role_policy_attachment" "fis" {
  role       = aws_iam_role.fis.name
  policy_arn = aws_iam_policy.fis.arn
}

# --- Stop condition: halt any experiment the moment web 5xx spikes ------------------------------------
resource "aws_cloudwatch_metric_alarm" "web_5xx_stop" {
  alarm_name          = "${local.name}-web-5xx-chaos-stop"
  alarm_description   = "FIS stop-condition: ${local.name} web 5xx/min (ALB + target) over threshold during a chaos experiment -> auto-halt."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  threshold           = var.web_5xx_threshold
  treat_missing_data  = "notBreaching"
  tags                = merge(local.tags, { "seqtoid.io/chaos" = "stop-condition" })
  metric_query {
    id          = "total5xx"
    expression  = "elb5xx + tgt5xx"
    label       = "web 5xx/min (ALB + target)"
    return_data = true
  }
  metric_query {
    id = "elb5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_ELB_5XX_Count"
      dimensions  = { LoadBalancer = data.aws_lb.web.arn_suffix }
      period      = 60
      stat        = "Sum"
    }
  }
  metric_query {
    id = "tgt5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_Target_5XX_Count"
      dimensions  = { LoadBalancer = data.aws_lb.web.arn_suffix }
      period      = 60
      stat        = "Sum"
    }
  }
}

locals {
  stop_condition = {
    source = "aws:cloudwatch:alarm"
    value  = aws_cloudwatch_metric_alarm.web_5xx_stop.arn
  }
}

# --- E4: terminate ONE web node ----------------------------------------------------------------------
resource "aws_fis_experiment_template" "terminate_one_node" {
  description = "E4: terminate one ${local.name} web node; validate nodegroup re-provision + PDB"
  role_arn    = aws_iam_role.fis.arn
  tags        = merge(local.tags, { "seqtoid.io/chaos" = "e4-terminate-node" })
  stop_condition {
    source = local.stop_condition.source
    value  = local.stop_condition.value
  }
  target {
    name           = "one-node"
    resource_type  = "aws:ec2:instance"
    selection_mode = "COUNT(1)"
    resource_tag {
      key   = var.node_target_tag_key
      value = var.node_target_tag_value
    }
    filter {
      path   = "State.Name"
      values = ["running"]
    }
  }
  action {
    name      = "terminate-node"
    action_id = "aws:ec2:terminate-instances"
    target {
      key   = "Instances"
      value = "one-node"
    }
  }
}

# --- AZ: terminate ALL web nodes in one AZ (cross-AZ survival) ----------------------------------------
resource "aws_fis_experiment_template" "interrupt_one_az" {
  description = "Chaos Gorilla: terminate all ${local.name} web nodes in ${var.chaos_az}; validate cross-AZ survival"
  role_arn    = aws_iam_role.fis.arn
  tags        = merge(local.tags, { "seqtoid.io/chaos" = "e-az-interruption" })
  stop_condition {
    source = local.stop_condition.source
    value  = local.stop_condition.value
  }
  target {
    name           = "web-nodes-in-az"
    resource_type  = "aws:ec2:instance"
    selection_mode = "ALL"
    resource_tag {
      key   = var.node_target_tag_key
      value = var.node_target_tag_value
    }
    filter {
      path   = "Placement.AvailabilityZone"
      values = [var.chaos_az]
    }
    filter {
      path   = "State.Name"
      values = ["running"]
    }
  }
  action {
    name      = "terminate-az-nodes"
    action_id = "aws:ec2:terminate-instances"
    target {
      key   = "Instances"
      value = "web-nodes-in-az"
    }
  }
}

# --- RDS: fail over the Aurora cluster ---------------------------------------------------------------
resource "aws_fis_experiment_template" "aurora_failover" {
  description = "E-RDS: fail over ${var.aurora_cluster_id} Aurora; validate app reconnect + zero data loss"
  role_arn    = aws_iam_role.fis.arn
  tags        = merge(local.tags, { "seqtoid.io/chaos" = "e-rds-failover" })
  stop_condition {
    source = local.stop_condition.source
    value  = local.stop_condition.value
  }
  target {
    name           = "aurora-cluster"
    resource_type  = "aws:rds:cluster"
    selection_mode = "ALL"
    resource_arns  = [local.aurora_arn]
  }
  action {
    name      = "failover-aurora"
    action_id = "aws:rds:failover-db-cluster"
    target {
      key   = "Clusters"
      value = "aurora-cluster"
    }
  }
}

# --- E7' network latency via SSM (clean HTTPChaos replacement) ----------------------------------------
resource "aws_fis_experiment_template" "ssm_network_latency" {
  description = "E7': ${local.name} network latency (200ms/60s) via AWSFIS-Run-Network-Latency SSM doc on one node"
  role_arn    = aws_iam_role.fis.arn
  tags        = merge(local.tags, { "seqtoid.io/chaos" = "e7-network-latency-ssm" })
  stop_condition {
    source = local.stop_condition.source
    value  = local.stop_condition.value
  }
  target {
    name           = "one-node"
    resource_type  = "aws:ec2:instance"
    selection_mode = "COUNT(1)"
    resource_tag {
      key   = var.node_target_tag_key
      value = var.node_target_tag_value
    }
    filter {
      path   = "State.Name"
      values = ["running"]
    }
  }
  action {
    name      = "network-latency"
    action_id = "aws:ssm:send-command"
    target {
      key   = "Instances"
      value = "one-node"
    }
    parameter {
      key   = "documentArn"
      value = "arn:${local.partition}:ssm:${var.region}::document/AWSFIS-Run-Network-Latency"
    }
    parameter {
      key   = "documentParameters"
      # Interface = ens5 (NOT eth0): AL2023 EKS nodes use predictable interface names; the primary ENI is
      # ens5 (confirmed on the nodegroup). eth0 -> "Interface eth0 does not exist" and the fault fails.
      value = jsonencode({ DelayMilliseconds = "200", DurationSeconds = "60", InstallDependencies = "True", Interface = "ens5" })
    }
    parameter {
      key   = "duration"
      value = "PT5M"
    }
  }
}

# --- E5' disk fill via SSM (fuse-blocked IOChaos replacement) -----------------------------------------
resource "aws_fis_experiment_template" "ssm_disk_fill" {
  description = "E5': ${local.name} disk fill (60%/60s) via AWSFIS-Run-Disk-Fill SSM doc on one node"
  role_arn    = aws_iam_role.fis.arn
  tags        = merge(local.tags, { "seqtoid.io/chaos" = "e5-disk-fill-ssm" })
  stop_condition {
    source = local.stop_condition.source
    value  = local.stop_condition.value
  }
  target {
    name           = "one-node"
    resource_type  = "aws:ec2:instance"
    selection_mode = "COUNT(1)"
    resource_tag {
      key   = var.node_target_tag_key
      value = var.node_target_tag_value
    }
    filter {
      path   = "State.Name"
      values = ["running"]
    }
  }
  action {
    name      = "disk-fill"
    action_id = "aws:ssm:send-command"
    target {
      key   = "Instances"
      value = "one-node"
    }
    parameter {
      key   = "documentArn"
      value = "arn:${local.partition}:ssm:${var.region}::document/AWSFIS-Run-Disk-Fill"
    }
    parameter {
      key   = "documentParameters"
      value = jsonencode({ Percent = "60", DurationSeconds = "60", InstallDependencies = "True" })
    }
    parameter {
      key   = "duration"
      value = "PT5M"
    }
  }
}
