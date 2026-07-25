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
  # karpenter is deliberately left OFF for now (the foundation already has a managed nodegroup;
  # add it in a follow-up with its NodePool/NodeClass + SQS interruption).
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

  tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
    Foundation  = "addons"
  }
}
