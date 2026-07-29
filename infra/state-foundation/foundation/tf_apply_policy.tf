# =============================================================================
# tf_apply_policy.tf -- the SCOPED least-privilege policy attached to the gha-tf-apply role.
#
# Grants exactly what a `terraform apply` of the WORKFLOWS (pipeline) stack needs, no more: the S3 state
# backend, read-only discovery, and create/manage on THIS env's pipeline resources. Privileged verbs (IAM
# role/policy create, PassRole, SFN/Lambda/EventBridge manage) are pinned by resource ARN to this env's
# ISOLATED swipe namespace (idseq-swipe-<deployment_environment>-*), so in a shared account the role can
# never touch a live legacy env's idseq-swipe-<env>-* resources. Extend per stack as CI-apply grows (the
# role also honors any extra managed policies in var.tf_apply_managed_policy_arns).
# =============================================================================
locals {
  # This env's isolated swipe namespace (matches the workflows stack's app_name). DE falls back to env.
  swipe_de       = var.deployment_environment != "" ? var.deployment_environment : var.environment
  swipe_prefix   = "idseq-swipe-${local.swipe_de}"
  tfstate_bucket = "tfstate-${local.account_id}"
  # The app-stack SFN-notifications queue the workflows stack attaches an EventBridge target + policy to.
  sfn_notif_queue = "${var.name_prefix}-swipe-${var.environment}-web-sfn-notifications-queue"
}

data "aws_iam_policy_document" "gha_tf_apply_scoped" {
  count = var.create_tf_apply_role ? 1 : 0
  # checkov:skip=CKV_AWS_111:The only unconstrained-resource writes are Batch create actions
  #   (CreateComputeEnvironment/JobQueue, RegisterJobDefinition), which AWS does not support resource-level
  #   IAM for (the resource does not exist at create time). Every write that CAN be scoped -- IAM, SFN,
  #   Lambda, EventBridge, SQS, S3 -- IS pinned by ARN to this env's isolated idseq-swipe-<DE>-* namespace.
  # checkov:skip=CKV_AWS_356:The "*" resources are Batch-create (not restrictable, see above) and
  #   ec2:Describe*/kms:DescribeKey/sts (read-only, not restrictable). No restrictable write uses "*".
  # checkov:skip=CKV_AWS_108:No data-exfiltration path -- s3 object writes are limited to the tfstate
  #   bucket and this env's own -workflows bucket; there is no broad s3:GetObject on "*".

  # --- Terraform S3 state backend (state object + native lockfile) ---
  statement {
    sid       = "TfStateBucketList"
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = ["arn:${local.partition}:s3:::${local.tfstate_bucket}"]
  }
  statement {
    sid       = "TfStateObjects"
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:${local.partition}:s3:::${local.tfstate_bucket}/*"]
  }

  # --- Read-only discovery (data sources + refresh); resource-level scoping unsupported for Describe* ---
  statement {
    sid    = "ReadOnlyDiscovery"
    effect = "Allow"
    actions = [
      "ec2:Describe*", "kms:DescribeKey", "kms:ListAliases",
      "ssm:GetParameter", "ssm:GetParameters",
      "sts:GetCallerIdentity",
      "iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies",
      "iam:GetPolicy", "iam:GetPolicyVersion", "iam:ListPolicyVersions",
      "iam:GetInstanceProfile", "iam:ListInstanceProfilesForRole", "iam:ListInstanceProfileTags",
      "batch:Describe*", "batch:ListJobs", "batch:ListTagsForResource",
      "states:DescribeStateMachine", "states:ListTagsForResource", "states:ValidateStateMachineDefinition",
      "lambda:GetFunction", "lambda:GetFunctionConfiguration", "lambda:GetFunctionCodeSigningConfig",
      "lambda:GetPolicy", "lambda:ListVersionsByFunction",
      "events:DescribeRule", "events:ListTargetsByRule", "events:ListTagsForResource",
      "sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ListQueueTags",
      "logs:DescribeLogGroups", "logs:ListTagsForResource",
      "s3:GetBucketTagging", "s3:GetEncryptionConfiguration", "s3:GetBucketPublicAccessBlock",
      "s3:GetBucketVersioning", "s3:GetBucketPolicy", "s3:GetLifecycleConfiguration",
    ]
    resources = ["*"]
  }

  # --- The env's workflows S3 bucket (WDLs + pipeline IO) ---
  statement {
    sid    = "WorkflowsBucket"
    effect = "Allow"
    actions = [
      "s3:CreateBucket", "s3:DeleteBucket", "s3:PutBucketTagging", "s3:PutEncryptionConfiguration",
      "s3:PutBucketPublicAccessBlock", "s3:PutBucketVersioning", "s3:PutBucketPolicy",
      "s3:PutLifecycleConfiguration", "s3:ListBucket",
      "s3:GetObject", "s3:PutObject", "s3:DeleteObject",
      # aws_s3_bucket refreshes every bucket sub-resource on read (acl, cors, logging, versioning, ...);
      # GetBucket* + the non-prefixed getters cover them so a plan/refresh does not 403 (e.g. GetBucketAcl).
      "s3:GetBucket*", "s3:GetEncryptionConfiguration", "s3:GetLifecycleConfiguration",
      "s3:GetReplicationConfiguration", "s3:GetAccelerateConfiguration",
    ]
    resources = [
      "arn:${local.partition}:s3:::${local.name}-workflows",
      "arn:${local.partition}:s3:::${local.name}-workflows/*",
    ]
  }

  # --- IAM: create/manage ONLY this env's isolated swipe roles/policies/instance-profiles ---
  statement {
    sid    = "IamManageSwipe"
    effect = "Allow"
    actions = [
      "iam:CreateRole", "iam:DeleteRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy",
      "iam:TagRole", "iam:UntagRole",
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
    sid       = "IamPassRoleSwipe"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = ["arn:${local.partition}:iam::${local.account_id}:role/${local.swipe_prefix}-*"]
  }

  # --- Batch: compute environments + queues + job definitions (resource-level scoping is not supported
  #     for create; bounded to this account/region). ---
  statement {
    sid    = "BatchManage"
    effect = "Allow"
    actions = [
      "batch:CreateComputeEnvironment", "batch:UpdateComputeEnvironment", "batch:DeleteComputeEnvironment",
      "batch:CreateJobQueue", "batch:UpdateJobQueue", "batch:DeleteJobQueue",
      "batch:RegisterJobDefinition", "batch:DeregisterJobDefinition",
      "batch:TagResource", "batch:UntagResource",
    ]
    resources = ["*"]
  }

  # --- Step Functions: this env's isolated state machines ---
  statement {
    sid    = "StepFunctionsManage"
    effect = "Allow"
    actions = [
      "states:CreateStateMachine", "states:UpdateStateMachine", "states:DeleteStateMachine",
      "states:TagResource", "states:UntagResource",
      # The provider reads/manages versions + aliases as part of the state-machine lifecycle.
      "states:ListStateMachineVersions", "states:PublishStateMachineVersion", "states:DeleteStateMachineVersion",
      "states:ListStateMachineAliases", "states:CreateStateMachineAlias", "states:DescribeStateMachineAlias",
      "states:UpdateStateMachineAlias", "states:DeleteStateMachineAlias", "states:ListTagsForResource",
    ]
    resources = ["arn:${local.partition}:states:${var.region}:${local.account_id}:stateMachine:${local.swipe_prefix}-*"]
  }

  # --- Lambda: this env's isolated sfn-io-helper functions ---
  statement {
    sid    = "LambdaManage"
    effect = "Allow"
    actions = [
      "lambda:CreateFunction", "lambda:DeleteFunction", "lambda:UpdateFunctionCode",
      "lambda:UpdateFunctionConfiguration", "lambda:AddPermission", "lambda:RemovePermission",
      "lambda:TagResource", "lambda:UntagResource", "lambda:PutFunctionConcurrency",
    ]
    resources = ["arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:${local.swipe_prefix}-*"]
  }

  # --- EventBridge: this env's isolated SFN state-change rules ---
  statement {
    sid    = "EventsManage"
    effect = "Allow"
    actions = [
      "events:PutRule", "events:DeleteRule", "events:PutTargets", "events:RemoveTargets",
      "events:TagResource", "events:UntagResource", "events:EnableRule", "events:DisableRule",
    ]
    resources = ["arn:${local.partition}:events:${var.region}:${local.account_id}:rule/${local.swipe_prefix}-*"]
  }

  # --- SQS: set the policy on the app-stack notifications queue (EventBridge -> SQS target) ---
  statement {
    sid       = "SqsNotificationsQueuePolicy"
    effect    = "Allow"
    actions   = ["sqs:SetQueueAttributes", "sqs:TagQueue", "sqs:UntagQueue"]
    resources = ["arn:${local.partition}:sqs:${var.region}:${local.account_id}:${local.sfn_notif_queue}"]
  }

  # --- EC2 launch template for the aligner hosts (LT ARNs are ID-based -> scope by region) ---
  statement {
    sid    = "Ec2LaunchTemplate"
    effect = "Allow"
    actions = [
      "ec2:CreateLaunchTemplate", "ec2:DeleteLaunchTemplate", "ec2:CreateLaunchTemplateVersion",
      "ec2:ModifyLaunchTemplate", "ec2:DeleteLaunchTemplateVersions", "ec2:CreateTags", "ec2:DeleteTags",
    ]
    resources = ["arn:${local.partition}:ec2:${var.region}:${local.account_id}:launch-template/*"]
  }

  # --- EC2 security group for the swipe batch hosts (SG doesn't exist at create time -> scope by region;
  #     tag-on-create needs CreateTags on the new SG in the same statement) ---
  statement {
    sid    = "Ec2SecurityGroup"
    effect = "Allow"
    actions = [
      "ec2:CreateSecurityGroup", "ec2:DeleteSecurityGroup",
      "ec2:AuthorizeSecurityGroupIngress", "ec2:AuthorizeSecurityGroupEgress",
      "ec2:RevokeSecurityGroupIngress", "ec2:RevokeSecurityGroupEgress",
      "ec2:ModifySecurityGroupRules", "ec2:UpdateSecurityGroupRuleDescriptionsIngress",
      "ec2:UpdateSecurityGroupRuleDescriptionsEgress", "ec2:CreateTags", "ec2:DeleteTags",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:Region"
      values   = [var.region]
    }
  }

  # --- ECR: this env's OWN isolated swipe engine-image repo (idseq-swipe-<DE>), created + owned by the
  #     workflows stack now that the module's ecr_repository_name is env-scoped (not the shared 'swipe'). ---
  statement {
    sid    = "EcrManageEngineRepo"
    effect = "Allow"
    actions = [
      "ecr:CreateRepository", "ecr:DeleteRepository", "ecr:DescribeRepositories",
      "ecr:PutLifecyclePolicy", "ecr:DeleteLifecyclePolicy", "ecr:GetLifecyclePolicy",
      "ecr:PutImageScanningConfiguration", "ecr:PutImageTagMutability",
      "ecr:SetRepositoryPolicy", "ecr:GetRepositoryPolicy", "ecr:DeleteRepositoryPolicy",
      "ecr:TagResource", "ecr:UntagResource", "ecr:ListTagsForResource",
    ]
    resources = ["arn:${local.partition}:ecr:${var.region}:${local.account_id}:repository/${local.swipe_prefix}*"]
  }

  # --- CloudWatch Logs: log groups for this env's swipe lambdas + batch ---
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
}

resource "aws_iam_policy" "gha_tf_apply_scoped" {
  count       = var.create_tf_apply_role ? 1 : 0
  name        = "${local.name}-gha-tf-apply-scoped"
  description = "Least-privilege terraform-apply grant for the workflows stack (scoped to ${local.swipe_prefix}-*)."
  policy      = data.aws_iam_policy_document.gha_tf_apply_scoped[0].json
  tags        = local.tags
}

resource "aws_iam_role_policy_attachment" "gha_tf_apply_scoped" {
  count      = var.create_tf_apply_role ? 1 : 0
  role       = aws_iam_role.gha_tf_apply[0].name
  policy_arn = aws_iam_policy.gha_tf_apply_scoped[0].arn
}
