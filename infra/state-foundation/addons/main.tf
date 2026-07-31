# =============================================================================
# addons/main.tf -- platform addons for the foundation's EKS cluster.
#
# The SSOT foundation builds a SIMPLE EKS cluster (foundation/modules/eks: core AWS addons only).
# This stack installs the PLATFORM addons the seqtoid-web app needs, using the same module dev uses
# (aws-ia/eks-blueprints-addons), invoked DIRECTLY against the foundation's cluster (not via the
# heavy aws-eks-cluster wrapper, which would create a second cluster).
#
# Runs AFTER the foundation (env-reconstitute provision order). The helm/kubernetes providers are
# configured from the live cluster via data sources -- so `terraform apply` here requires the cluster
# to already exist and be reachable. NOTE: like other addon/helm stacks this may need the CI/linux
# apply path if a transitive provider lacks a darwin/arm64 build (the "Rosetta wall").
# =============================================================================

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}

# The foundation cluster (name = <name_prefix>-<environment>).
data "aws_eks_cluster" "this" {
  name = "${var.name_prefix}-${var.environment}"
}
data "aws_eks_cluster_auth" "this" {
  name = "${var.name_prefix}-${var.environment}"
}

locals {
  oidc_issuer_host  = replace(data.aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "")
  oidc_provider_arn = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/${local.oidc_issuer_host}"

  # external-dns: distinct TXT owner per cluster; cross-account when an assume-role ARN is set.
  external_dns_txt_owner     = coalesce(var.external_dns_txt_owner_id, "${var.name_prefix}-${var.environment}")
  external_dns_cross_account = var.external_dns_assume_role_arn != ""
  external_dns_values = yamlencode({
    provider      = "aws"
    policy        = var.external_dns_policy
    txtOwnerId    = local.external_dns_txt_owner
    txtPrefix     = "extdns-"
    domainFilters = var.external_dns_domain == "" ? [] : [var.external_dns_domain]
    # The pinned external-dns chart (1.14.3) does NOT translate `zoneIdFilters` or `aws.assumeRoleArn`
    # into CLI flags (only domainFilters/policy/txt* render), so pass those two as RAW extraArgs --
    # proven live 2026-07-25 (without them external-dns looks in the LOCAL account, finds no seqtoid.org
    # zone, and creates nothing). Region comes from the pod's AWS_DEFAULT_REGION (IRSA); no aws block.
    extraArgs = concat(
      [for z in var.external_dns_zone_id_filters : "--zone-id-filter=${z}"],
      local.external_dns_cross_account ? ["--aws-assume-role=${var.external_dns_assume_role_arn}"] : [],
    )
  })
}

# Cross-account only: lets the external-dns IRSA role assume the prod DNS-writer role. Merged into the
# external-dns IRSA policy via external_dns.source_policy_documents below.
data "aws_iam_policy_document" "external_dns_assume" {
  count = local.external_dns_cross_account ? 1 : 0
  statement {
    sid       = "AssumeCrossAccountDnsWriter"
    effect    = "Allow"
    actions   = ["sts:AssumeRole"]
    resources = [var.external_dns_assume_role_arn]
  }
}

provider "kubernetes" {
  host                   = data.aws_eks_cluster.this.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
  token                  = data.aws_eks_cluster_auth.this.token
}

provider "helm" {
  kubernetes {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
    token                  = data.aws_eks_cluster_auth.this.token
  }
}

module "addons" {
  source = "aws-ia/eks-blueprints-addons/aws"
  # Pinned EXACTLY to 1.22.0 (what dev runs): it constrains helm to v2 (>= 2.9, < 3.0). Newer 1.x
  # releases require helm v3 and would conflict with the v2 pin in versions.tf.
  version = "1.22.0"

  cluster_name      = data.aws_eks_cluster.this.name
  cluster_endpoint  = data.aws_eks_cluster.this.endpoint
  cluster_version   = data.aws_eks_cluster.this.version
  oidc_provider_arn = local.oidc_provider_arn

  # Core platform addons for the seqtoid-web app path. Each creates its IRSA role + helm release.
  #   LBC            -> ALB ingress (the app's public edge)
  #   cert-manager   -> TLS certs
  #   external-dns   -> Route53 records for ingress hosts
  #   metrics-server -> HPA / kubectl top
  #   argo-rollouts  -> blue/green (pingPong) deploys
  #   argocd         -> GitOps engine the reconstitute bootstrap stage syncs the app-of-apps into
  # Karpenter (prod-preview only, gated on enable_karpenter): installs the controller + its IRSA, the node
  # IAM role + instance profile, and the SQS interruption queue + EventBridge rules -- so Karpenter can
  # provision right-sized app nodes on demand and consolidate empty ones to ZERO (the "literal 0-node app
  # capacity" the foundation managed nodegroup can't do -- it keeps a >=1 system floor). The NodePool +
  # EC2NodeClass CRs (what to provision + consolidation policy) are applied via Argo from the deploy repo.
  # Disabled (default) for dev/staging/sandbox/prod -> the module creates nothing here for them.
  enable_karpenter = var.enable_karpenter
  # Deterministic node IAM role name so the EC2NodeClass (deploy repo) can reference it by spec.role.
  karpenter_node = {
    iam_role_use_name_prefix = false
  }
  enable_aws_load_balancer_controller = true
  # Disable the LBC SERVICE mutator webhook. By default LBC registers a mutating webhook on ALL
  # Service creations (failurePolicy=Fail); while the LBC pods are still starting, that webhook has
  # no endpoints, so every other addon that creates a Service (cert-manager, etc.) fails with
  # "no endpoints available for service aws-load-balancer-webhook-service". We use ingress -> ALB,
  # not LoadBalancer-type Services, so this webhook is unneeded -- turning it off removes the race.
  aws_load_balancer_controller = {
    set = [
      {
        name  = "enableServiceMutatorWebhook"
        value = "false"
      },
      # EKS managed nodes run IMDSv2 with a hop limit that blocks pods, so the LBC can't introspect
      # the VPC id from instance metadata (it crash-loops with a 401). Pass it (and region) explicitly.
      {
        name  = "vpcId"
        value = data.aws_eks_cluster.this.vpc_config[0].vpc_id
      },
      {
        name  = "region"
        value = var.region
      }
    ]
  }
  enable_cert_manager   = true
  enable_external_dns   = true
  enable_metrics_server = true
  enable_argo_rollouts  = true
  enable_argocd         = true

  external_dns_route53_zone_arns = var.external_dns_zone_arns

  # external-dns: DETERMINISTIC IRSA role name (role_name_use_prefix=false) so the prod DNS-writer
  # role can trust it by exact ARN (arn:aws:iam::<acct>:role/<prefix>-<env>-external-dns). The values
  # set the domain/zone filters, upsert-only policy, per-cluster TXT owner, and -- cross-account only --
  # the assume-role ARN. source_policy_documents adds sts:AssumeRole on the prod writer role.
  external_dns = merge(
    {
      role_name            = "${var.name_prefix}-${var.environment}-external-dns"
      role_name_use_prefix = false
      values               = [local.external_dns_values]
    },
    local.external_dns_cross_account ? {
      source_policy_documents = [data.aws_iam_policy_document.external_dns_assume[0].json]
    } : {}
  )

  tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
    Foundation  = "addons"
  }
}

# Karpenter node identity + interruption queue, for the deploy-repo EC2NodeClass/NodePool (null when
# enable_karpenter=false). The EC2NodeClass sets spec.role = node_iam_role_name; Karpenter reads the queue.
output "karpenter_node_iam_role_name" {
  value = try(module.addons.karpenter.node_iam_role_name, null)
}
output "karpenter_node_instance_profile_name" {
  value = try(module.addons.karpenter.node_instance_profile_name, null)
}
output "karpenter_sqs_queue_name" {
  value = try(module.addons.karpenter.sqs.queue_name, null)
}
