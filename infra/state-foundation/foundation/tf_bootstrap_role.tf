# =============================================================================
# tf_bootstrap_role.tf -- the PRIVILEGED GitHub Actions OIDC role that applies the FOUNDATION stack from CI
# (.github/workflows/tf-bootstrap.yml). Separate from gha-tf-apply on purpose: foundation CREATES and owns
# the account IAM -- including the gha-tf-apply role -- and gha-tf-apply is deliberately unable to modify
# itself or foundation IAM (the self-modification boundary in tf_apply_policy.tf, an anti privilege-
# escalation control). So the tf-apply role cannot apply foundation. This bootstrap role is the ONE
# privileged path allowed to apply foundation from CI, so foundation changes no longer require a local
# operator-admin apply.
#
# SECURITY MODEL (review focus): safety rests on the GATE + the WORKFLOW PINNING, not IAM least-privilege --
#   1. TRUST is tight: web-identity from GitHub OIDC, aud=sts.amazonaws.com, and the sub is pinned to EXACTLY
#      `repo:<org>/<repo>:environment:tf-bootstrap-<env>` -- a DISTINCT GitHub Environment from tf-apply-<env>,
#      configured with STRICTER required reviewers. That `environment:` claim only appears when a job runs
#      against that Environment, so a bootstrap apply cannot start until a human approves that specific run.
#      Per-env, so a staging bootstrap can never assume the prod role.
#   2. WORKFLOW PINNING: .github/workflows/tf-bootstrap.yml is HARD-pinned to stack=state-foundation/foundation
#      (there is no free-text stack input) -- this role is only ever used for the foundation stack, never as a
#      general-purpose admin path for other stacks.
#   3. create_tf_bootstrap_role toggles it off entirely for envs that must never CI-bootstrap.
#
# PERMISSIONS: foundation provisions VPC/subnets/NAT/EKS/KMS/ECR/RDS/ElastiCache/OpenSearch/Route53 AND the
# account IAM roles/policies (including the gha-tf-apply role and this bootstrap role itself, which a
# re-apply must be able to refresh/update). A scoped policy would have to enumerate nearly every AWS service
# AND still grant self-managing IAM -- neither meaningfully tighter nor maintainable. So this role is granted
# PowerUserAccess + IAMFullAccess by default via tf_bootstrap_managed_policy_arns: full service access + full
# IAM (foundation MUST manage IAM), while deliberately WITHHOLDING the Organizations/account/billing that
# AdministratorAccess would add. NOTE: PowerUserAccess ALONE is insufficient -- it excludes IAM entirely, so
# foundation's iam:CreateRole/PassRole/etc. would fail; IAMFullAccess is required alongside it. The real
# control is the reviewer-gated tf-bootstrap-<env> Environment + the foundation-only workflow pinning, not
# the IAM boundary. (Set the var to ["arn:aws:iam::aws:policy/AdministratorAccess"] if you want full admin.)
# =============================================================================

data "aws_iam_policy_document" "gha_tf_bootstrap_assume" {
  count = var.create_tf_bootstrap_role ? 1 : 0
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
    # Pinned to this env's OWN, stricter reviewer-gated GitHub Environment (tf-bootstrap-<env>) -- a
    # different Environment than tf-apply-<env>. The Environment approval is the human gate; per-env so
    # roles never cross environments.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.tf_apply_org}/${var.tf_apply_repo}:environment:tf-bootstrap-${var.environment}"]
    }
  }
}

resource "aws_iam_role" "gha_tf_bootstrap" {
  count              = var.create_tf_bootstrap_role ? 1 : 0
  name               = "${local.name}-gha-tf-bootstrap"
  assume_role_policy = data.aws_iam_policy_document.gha_tf_bootstrap_assume[0].json
  # Even with a stolen web-identity token, the assumed session is capped at 1h.
  max_session_duration = 3600
  tags                 = local.tags
}

# Attach the managed policy set (PowerUserAccess + IAMFullAccess by default -- see the header for why).
resource "aws_iam_role_policy_attachment" "gha_tf_bootstrap" {
  # checkov:skip=CKV2_AWS_56:IAMFullAccess is REQUIRED here, not incidental -- the foundation stack manages
  #   account IAM (it creates the gha-tf-apply role, the EKS IRSA roles, the rds-proxy role, and the GitHub
  #   OIDC provider), and PowerUserAccess deliberately EXCLUDES IAM, so a foundation apply would fail on
  #   iam:CreateRole/PassRole without it. This is the single privileged, foundation-ONLY bootstrap role; its
  #   safety is the reviewer-gated tf-bootstrap-<env> Environment (prevent_self_review = two-person rule) +
  #   the tf-bootstrap.yml hard stack pin, NOT the IAM policy scope. Override tf_bootstrap_managed_policy_arns
  #   to drop it only if foundation stops managing IAM.
  for_each   = var.create_tf_bootstrap_role ? toset(var.tf_bootstrap_managed_policy_arns) : toset([])
  role       = aws_iam_role.gha_tf_bootstrap[0].name
  policy_arn = each.value
}

output "gha_tf_bootstrap_role_arn" {
  description = "ARN of the GitHub Actions foundation-bootstrap role for this env (empty if not created)."
  value       = var.create_tf_bootstrap_role ? aws_iam_role.gha_tf_bootstrap[0].arn : ""
}
