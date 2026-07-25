# =============================================================================
# dns-delegation/main.tf -- cross-account external-dns writer role (PROD account).
#
# seqtoid.org is hosted in the PROD account (283694049553); the rehearsal envs run in OTHER accounts
# (sandbox = support 941377154785). Route53 has NO resource policy, so the ONLY way a cluster in
# another account can manage records in seqtoid.org is to ASSUME a role in the prod account. This
# stack creates that role, scoped to exactly the seqtoid.org zone, and trusts the consumer clusters'
# external-dns IRSA roles.
#
# HELD: this applies into the PROD account. It is authored + validated here but MUST NOT be applied
# without Tom's go and prod credentials (per staging/prod-gated doctrine). It touches ONLY a new IAM
# role -- it never modifies existing prod DNS records or infra -- but it grants write on the
# customer-facing zone, so it gets a deliberate, reviewed apply.
#
#   AWS_PROFILE=idseq-prod terraform init -backend-config=backend.prod.hcl
#   AWS_PROFILE=idseq-prod terraform apply    # only when explicitly approved
# =============================================================================

provider "aws" {
  region = var.region
  # Fail closed if pointed at the wrong account -- this stack only ever belongs in the DNS-owner
  # (prod) account.
  allowed_account_ids = [var.dns_account_id]
  default_tags {
    tags = merge({ ManagedBy = "terraform", Stack = "dns-delegation" }, var.tags)
  }
}

data "aws_partition" "current" {}

locals {
  # The account ROOTS of the trusted external-dns roles. We trust the root + an aws:PrincipalArn
  # condition (below) rather than naming the role ARNs directly as principals, because a trust policy
  # that names a principal which does NOT exist yet is rejected by IAM (MalformedPolicyDocument:
  # Invalid principal). The consumer external-dns roles only exist AFTER a spin-up (and are recreated
  # each reconstitute cycle), so the role-ARN-as-principal form would make this stack un-appliable
  # whenever the sandbox is torn down. Root always exists; the condition keeps it scoped to the exact
  # role ARNs. Derives the roots from the same role-ARN list so there is a single source of truth.
  trusted_account_roots = distinct([
    for arn in var.trusted_externaldns_role_arns :
    "arn:${data.aws_partition.current.partition}:iam::${split(":", arn)[4]}:root"
  ])
}

# --- Trust: the consumer clusters' external-dns IRSA roles may assume this role ----------------
data "aws_iam_policy_document" "assume" {
  statement {
    sid     = "ConsumerExternalDnsAssume"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = local.trusted_account_roots
    }
    # Scope to the EXACT external-dns role ARN(s) -- root trust alone would let any principal in the
    # consumer account assume this. ArnLike (not StringEquals) so it still matches after the role is
    # recreated by reconstitute (same name -> same ARN).
    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = var.trusted_externaldns_role_arns
    }
  }
}

# --- Permissions: change records in the seqtoid.org zone ONLY ----------------------------------
data "aws_iam_policy_document" "perms" {
  statement {
    sid       = "ChangeRecordsInSeqtoidOrg"
    effect    = "Allow"
    actions   = ["route53:ChangeResourceRecordSets", "route53:ListResourceRecordSets", "route53:GetHostedZone"]
    resources = ["arn:${data.aws_partition.current.partition}:route53:::hostedzone/${var.seqtoid_org_zone_id}"]
  }
  # external-dns needs to enumerate zones to resolve the zone id; these do not support resource-level
  # scoping. Read-only listing across zones is acceptable (no write).
  statement {
    sid       = "ListZones"
    effect    = "Allow"
    actions   = ["route53:ListHostedZones", "route53:ListHostedZonesByName", "route53:ListTagsForResource"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "dnswriter" {
  name                 = var.role_name
  assume_role_policy   = data.aws_iam_policy_document.assume.json
  max_session_duration = 3600
  description          = "Cross-account external-dns writer for the seqtoid.org zone (assumed by rehearsal-env clusters)."
}

resource "aws_iam_role_policy" "dnswriter" {
  name   = "seqtoid-org-records"
  role   = aws_iam_role.dnswriter.id
  policy = data.aws_iam_policy_document.perms.json
}
