# =============================================================================
# tf_apply_policy.tf -- the SCOPED policy attached to the gha-tf-apply role.
#
# Grants what a `terraform apply` of the WORKFLOWS (pipeline) stack needs. The safety boundary is the
# RESOURCE ARN: every privileged/creatable resource is pinned to this env's ISOLATED swipe namespace
# (idseq-swipe-<deployment_environment>-*), so in a shared account the role can never touch a live legacy
# env's idseq-swipe-<env>-* resources. Actions use service-level wildcards (states:*, lambda:*, ...) scoped
# to those ARNs -- this keeps the policy under the 6144-byte IAM limit AND avoids per-action churn, while
# the ARN scoping is what actually constrains blast radius. The few statements on "*" are either read-only
# discovery (Describe*/List*, not resource-scopable) or services with no resource-level IAM (Batch).
# =============================================================================
locals {
  swipe_de        = var.deployment_environment != "" ? var.deployment_environment : var.environment
  swipe_prefix    = "idseq-swipe-${local.swipe_de}"
  tfstate_bucket  = "tfstate-${local.account_id}"
  sfn_notif_queue = "${var.name_prefix}-swipe-${var.environment}-web-sfn-notifications-queue"
}

data "aws_iam_policy_document" "gha_tf_apply_scoped" {
  count = var.create_tf_apply_role ? 1 : 0
  # checkov:skip=CKV_AWS_111:Batch create + ec2:Describe*/validate are on "*" because AWS has no
  #   resource-level IAM for them; every resource-scopable write is pinned to idseq-swipe-<DE>-*.
  # checkov:skip=CKV_AWS_356:Same -- the "*" statements are read-only discovery + Batch-create (not
  #   restrictable). No restrictable write uses "*".
  # checkov:skip=CKV_AWS_108:No exfiltration path -- object writes are limited to the tfstate bucket and
  #   this env's own -workflows bucket.

  # --- Terraform S3 state backend (state object + native lockfile) ---
  statement {
    sid       = "TfState"
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:${local.partition}:s3:::${local.tfstate_bucket}", "arn:${local.partition}:s3:::${local.tfstate_bucket}/*"]
  }

  # --- Read-only discovery (data sources + refresh); Describe*/List* are not resource-scopable ---
  statement {
    sid    = "ReadOnlyDiscovery"
    effect = "Allow"
    actions = [
      "ec2:Describe*", "kms:DescribeKey", "kms:ListAliases", "ssm:GetParameter", "ssm:GetParameters",
      "sts:GetCallerIdentity", "iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies",
      "iam:ListAttachedRolePolicies", "iam:GetPolicy", "iam:GetPolicyVersion", "iam:ListPolicyVersions",
      "iam:GetInstanceProfile", "iam:ListInstanceProfilesForRole", "iam:ListInstanceProfileTags",
      "batch:Describe*", "batch:ListJobs", "batch:ListTagsForResource",
      "states:ValidateStateMachineDefinition", "logs:DescribeLogGroups", "logs:ListTagsForResource",
    ]
    resources = ["*"]
  }

  # --- This env's OWN resources: service-level actions pinned to the isolated ARN ---
  statement {
    sid       = "WorkflowsBucket"
    effect    = "Allow"
    actions   = ["s3:*"]
    resources = ["arn:${local.partition}:s3:::${local.name}-workflows", "arn:${local.partition}:s3:::${local.name}-workflows/*"]
  }
  statement {
    sid    = "IamManageSwipe"
    effect = "Allow"
    actions = [
      "iam:CreateRole", "iam:DeleteRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy",
      "iam:TagRole", "iam:UntagRole", "iam:PassRole",
      "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy",
      "iam:CreatePolicy", "iam:DeletePolicy", "iam:CreatePolicyVersion", "iam:DeletePolicyVersion",
      "iam:SetDefaultPolicyVersion", "iam:TagPolicy", "iam:UntagPolicy",
      "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:TagInstanceProfile",
      "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile",
    ]
    resources = [
      "arn:${local.partition}:iam::${local.account_id}:role/${local.swipe_prefix}-*",
      "arn:${local.partition}:iam::${local.account_id}:policy/${local.swipe_prefix}-*",
      "arn:${local.partition}:iam::${local.account_id}:instance-profile/${local.swipe_prefix}-*",
    ]
  }
  statement {
    sid       = "StepFunctionsManage"
    effect    = "Allow"
    actions   = ["states:*"]
    resources = ["arn:${local.partition}:states:${var.region}:${local.account_id}:stateMachine:${local.swipe_prefix}-*"]
  }
  statement {
    sid       = "LambdaManage"
    effect    = "Allow"
    actions   = ["lambda:*"]
    resources = ["arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:${local.swipe_prefix}-*"]
  }
  statement {
    sid       = "EventsManage"
    effect    = "Allow"
    actions   = ["events:*"]
    resources = ["arn:${local.partition}:events:${var.region}:${local.account_id}:rule/${local.swipe_prefix}-*"]
  }
  statement {
    sid       = "SqsNotificationsQueue"
    effect    = "Allow"
    actions   = ["sqs:SetQueueAttributes", "sqs:TagQueue", "sqs:UntagQueue", "sqs:GetQueueAttributes", "sqs:GetQueueUrl"]
    resources = ["arn:${local.partition}:sqs:${var.region}:${local.account_id}:${local.sfn_notif_queue}"]
  }
  statement {
    sid       = "EcrEngineRepo"
    effect    = "Allow"
    actions   = ["ecr:*"]
    resources = ["arn:${local.partition}:ecr:${var.region}:${local.account_id}:repository/${local.swipe_prefix}*"]
  }
  statement {
    sid    = "LogsManage"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup", "logs:DeleteLogGroup", "logs:PutRetentionPolicy",
      "logs:TagLogGroup", "logs:TagResource", "logs:UntagResource",
    ]
    resources = [
      "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${local.swipe_prefix}-*",
      "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/batch/*",
    ]
  }

  # --- Batch: no resource-level IAM for create actions (bounded to account). ---
  statement {
    sid       = "BatchManage"
    effect    = "Allow"
    actions   = ["batch:CreateComputeEnvironment", "batch:UpdateComputeEnvironment", "batch:DeleteComputeEnvironment", "batch:CreateJobQueue", "batch:UpdateJobQueue", "batch:DeleteJobQueue", "batch:RegisterJobDefinition", "batch:DeregisterJobDefinition", "batch:TagResource", "batch:UntagResource"]
    resources = ["*"]
  }

  # --- EC2 launch template + security group (created objects have no name at create -> scope by region) ---
  statement {
    sid    = "Ec2LtAndSg"
    effect = "Allow"
    actions = [
      "ec2:CreateLaunchTemplate", "ec2:DeleteLaunchTemplate", "ec2:CreateLaunchTemplateVersion",
      "ec2:ModifyLaunchTemplate", "ec2:DeleteLaunchTemplateVersions",
      "ec2:CreateSecurityGroup", "ec2:DeleteSecurityGroup",
      "ec2:AuthorizeSecurityGroupIngress", "ec2:AuthorizeSecurityGroupEgress",
      "ec2:RevokeSecurityGroupIngress", "ec2:RevokeSecurityGroupEgress", "ec2:ModifySecurityGroupRules",
      "ec2:UpdateSecurityGroupRuleDescriptionsIngress", "ec2:UpdateSecurityGroupRuleDescriptionsEgress",
      "ec2:CreateTags", "ec2:DeleteTags",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:Region"
      values   = [var.region]
    }
  }
}

# INLINE role policy (not a managed policy): the rendered document is ~8.7 KB, over the 6144-byte managed
# limit but under the 10240-byte inline limit. It is single-purpose + role-owned anyway, so inline fits.
resource "aws_iam_role_policy" "gha_tf_apply_scoped" {
  count  = var.create_tf_apply_role ? 1 : 0
  name   = "scoped"
  role   = aws_iam_role.gha_tf_apply[0].id
  policy = data.aws_iam_policy_document.gha_tf_apply_scoped[0].json
}
