# =============================================================================
# tf_apply_role.tf -- the GitHub Actions OIDC role that runs `terraform apply` for THIS env's stacks from
# CI (.github/workflows/tf-apply.yml). This exists because some stacks cannot apply on an arm64 dev machine
# (the swipe module transitively pins the template provider, which has no darwin_arm64 build -- the "Rosetta
# wall"); GitHub's linux/amd64 runners have no such problem. No static AWS keys in CI.
#
# SECURITY MODEL (review focus):
#   1. TRUST is tight: web-identity from GitHub OIDC, aud=sts.amazonaws.com, and the sub is pinned to
#      exactly `repo:<org>/<tf_apply_repo>:environment:tf-apply-<env>`. That `environment:` claim only
#      appears when a job runs against the GitHub Environment named `tf-apply-<env>`, which is configured
#      with REQUIRED REVIEWERS -- so an apply cannot start until a human approves that specific run. Each
#      env's role trusts only its OWN environment, so a staging apply can never assume the prod role.
#   2. PERMISSIONS are LEAST-PRIVILEGE: the role is attached a SCOPED custom policy (tf_apply_policy.tf)
#      that grants only what a workflows-stack apply needs, with privileged verbs (IAM create/PassRole,
#      SFN/Lambda/EventBridge manage) pinned by ARN to this env's isolated swipe namespace
#      (idseq-swipe-<deployment_environment>-*). It grants NO managed policy by default;
#      tf_apply_managed_policy_arns (default []) is only for deliberately adding broader grants later.
#   3. create_tf_apply_role toggles it off entirely for envs that should never CI-apply.
# =============================================================================

data "aws_iam_policy_document" "gha_tf_apply_assume" {
  count = var.create_tf_apply_role ? 1 : 0
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    effect  = "Allow"
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Pinned to this env's own reviewer-gated GitHub Environment (tf-apply-<env>). Not a ref/branch match:
    # the environment gate is the human approval, and it is per-env so roles never cross environments.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.tf_apply_org}/${var.tf_apply_repo}:environment:tf-apply-${var.environment}"]
    }
  }
}

resource "aws_iam_role" "gha_tf_apply" {
  count              = var.create_tf_apply_role ? 1 : 0
  name               = "${local.name}-gha-tf-apply"
  assume_role_policy = data.aws_iam_policy_document.gha_tf_apply_assume[0].json
  # Even with a stolen web-identity token, the assumed session is capped at 1h.
  max_session_duration = 3600
  tags                 = local.tags
}

# Attach ONLY the policies explicitly listed in tf_apply_managed_policy_arns (empty by default -> inert).
resource "aws_iam_role_policy_attachment" "gha_tf_apply" {
  for_each   = var.create_tf_apply_role ? toset(var.tf_apply_managed_policy_arns) : toset([])
  role       = aws_iam_role.gha_tf_apply[0].name
  policy_arn = each.value
}

output "gha_tf_apply_role_arn" {
  description = "ARN of the GitHub Actions terraform-apply role for this env (empty if not created)."
  value       = var.create_tf_apply_role ? aws_iam_role.gha_tf_apply[0].arn : ""
}
