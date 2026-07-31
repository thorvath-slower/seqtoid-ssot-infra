# =============================================================================
# tf_apply_policy_data.tf -- extends the gha-tf-apply role to PLAN + APPLY the
# state-foundation/data stack (Aurora MySQL 8 / ElastiCache Redis / OpenSearch
# heatmap domain), on top of the workflows-stack grants in tf_apply_policy.tf.
#
# WHY A SEPARATE MANAGED POLICY (not a 2nd inline / not appended to the inline):
#   The inline `scoped` policy already renders to ~8.7 KB. The IAM aggregate limit
#   for ALL inline policies on a role is 10240 chars, so appending these statements
#   (or adding a 2nd inline policy) would overflow that shared budget. A customer-
#   managed policy has its OWN 6144-char budget; the data-stack grants render well
#   under it, and attaching it leaves the inline document untouched. See
#   [[verify-all-ci-gates-before-merge]] discipline: each document under its limit.
#
# SAFETY MODEL (identical to tf_apply_policy.tf): every resource-scopable write is
# pinned by ARN to THIS env's resource-name prefix (local.name = <name_prefix>-<env>,
# e.g. seqtoid-sandbox) -- the exact prefix the data stack names all its resources
# with. In a shared account the role can never touch another env's data tier. The
# only "*" statement is read-only discovery (Describe*/List*, not resource-scopable).
# =============================================================================

data "aws_iam_policy_document" "gha_tf_apply_data" {
  count = var.create_tf_apply_role ? 1 : 0
  # checkov:skip=CKV_AWS_111:The "*" statement is read-only discovery (rds/elasticache/es Describe*+List*),
  #   which AWS does not expose resource-level IAM for. Every resource-scopable write below is pinned to
  #   this env's ARN prefix (local.name-*).
  # checkov:skip=CKV_AWS_356:Same -- the only "*" is non-resource-scopable read-only discovery.

  # --- Read-only discovery for the data stack's refresh/plan; Describe*/List* are not resource-scopable.
  #     (This is the fix for the SMP-1616 plan failure: rds:DescribeDBSubnetGroups /
  #      elasticache:DescribeCacheSubnetGroups AccessDenied at refresh.) ---
  statement {
    sid    = "DataReadOnlyDiscovery"
    effect = "Allow"
    actions = [
      "rds:Describe*", "rds:ListTagsForResource",
      "elasticache:Describe*", "elasticache:ListTagsForResource",
      "es:Describe*", "es:ListTags", "es:GetCompatibleVersions",
    ]
    resources = ["*"]
  }

  # --- Aurora MySQL 8: rds:* pinned to this env's cluster / instances / subnet group.
  #     cluster_identifier = local.name (exact); instances = local.name-<idx>; subnet group = local.name-aurora.
  #     (RDS Proxy is deliberately NOT here -- see the note at the bottom of this file.) ---
  statement {
    sid     = "RdsManage"
    effect  = "Allow"
    actions = ["rds:*"]
    resources = [
      "arn:${local.partition}:rds:${var.region}:${local.account_id}:cluster:${local.name}",
      "arn:${local.partition}:rds:${var.region}:${local.account_id}:db:${local.name}-*",
      "arn:${local.partition}:rds:${var.region}:${local.account_id}:subgrp:${local.name}-*",
    ]
  }

  # --- ElastiCache Redis: elasticache:* pinned to this env's replication group + subnet group
  #     (both named local.name-redis). ---
  statement {
    sid     = "ElastiCacheManage"
    effect  = "Allow"
    actions = ["elasticache:*"]
    resources = [
      "arn:${local.partition}:elasticache:${var.region}:${local.account_id}:replicationgroup:${local.name}-*",
      "arn:${local.partition}:elasticache:${var.region}:${local.account_id}:subnetgroup:${local.name}-*",
    ]
  }

  # --- OpenSearch heatmap domain: es:* pinned to this env's domain (local.name-heatmap-es) + its sub-paths. ---
  statement {
    sid     = "OpenSearchManage"
    effect  = "Allow"
    actions = ["es:*"]
    resources = [
      "arn:${local.partition}:es:${var.region}:${local.account_id}:domain/${local.name}-heatmap-es",
      "arn:${local.partition}:es:${var.region}:${local.account_id}:domain/${local.name}-heatmap-es/*",
    ]
  }

  # --- The data stack's ONE IAM role: the RDS Proxy service role (aws_iam_role.rds_proxy,
  #     name local.name-rds-proxy) + its inline read-master-secret policy. Pinned EXACTLY to that role
  #     name -- NOT local.name-* -- so the tf-apply role can never modify itself (local.name-gha-tf-apply)
  #     or any other env role (mirrors the IamManageSwipe self-modification boundary). ---
  statement {
    sid    = "RdsProxyIamRole"
    effect = "Allow"
    actions = [
      "iam:CreateRole", "iam:DeleteRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy",
      "iam:TagRole", "iam:UntagRole", "iam:PassRole", "iam:GetRole",
      "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:GetRolePolicy", "iam:ListRolePolicies",
    ]
    resources = ["arn:${local.partition}:iam::${local.account_id}:role/${local.name}-rds-proxy"]
  }

  # --- KMS: RDS (aws_rds_cluster.aurora.kms_key_id) and OpenSearch (encrypt_at_rest) are encrypted with
  #     the foundation's app CMK. Creating a CMK-encrypted RDS/OpenSearch resource requires the caller to
  #     hold kms:CreateGrant on that key (the service creates a grant to use it). Pinned to the exact key
  #     ARN, and constrained to grants the service creates for AWS resources. ElastiCache at-rest uses the
  #     default aws/elasticache key (no kms_key_id), so it needs no grant here. ---
  statement {
    sid       = "KmsCreateGrantAppKey"
    effect    = "Allow"
    actions   = ["kms:CreateGrant"]
    resources = [aws_kms_key.app.arn]
    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }
  }
}

# Customer-managed policy (6144-char budget of its own) + a dedicated attachment to the tf-apply role.
# This is applied by the foundation apply (operator-admin / reconstitute provision), NOT the CI tf-apply
# channel -- the tf-apply role cannot modify itself.
resource "aws_iam_policy" "gha_tf_apply_data" {
  count       = var.create_tf_apply_role ? 1 : 0
  name        = "${local.name}-gha-tf-apply-data"
  description = "Data-stack (RDS/ElastiCache/OpenSearch) plan+apply grants for the gha-tf-apply role, ARN-scoped to this env."
  policy      = data.aws_iam_policy_document.gha_tf_apply_data[0].json
  tags        = local.tags
}

resource "aws_iam_role_policy_attachment" "gha_tf_apply_data" {
  count      = var.create_tf_apply_role ? 1 : 0
  role       = aws_iam_role.gha_tf_apply[0].name
  policy_arn = aws_iam_policy.gha_tf_apply_data[0].arn
}

# -----------------------------------------------------------------------------
# DELIBERATELY OUT OF SCOPE: the RDS Proxy RESOURCE (aws_db_proxy.aurora +
# aws_db_proxy_default_target_group + aws_db_proxy_target). Its ARN is
# arn:...:rds:...:db-proxy:prx-<generated-id> (and target-group:prx-tg-<id>) -- a
# service-generated id, NOT the resource name -- so it CANNOT be pinned by the
# local.name-* prefix the way every grant above is. These resources are created
# ONLY when ha_profile != "" (prod-preview only; count 0 for dev/staging/sandbox/
# prod), so the lean data-stack plan/apply this ticket unblocks never creates them.
# Rather than guess a broad db-proxy:* grant, this is left for a scoped follow-up
# (tag-conditioned rds:CreateDBProxy on the Foundation=data tag) if/when a
# prod-preview data apply is ever routed through the CI tf-apply role.
# -----------------------------------------------------------------------------
