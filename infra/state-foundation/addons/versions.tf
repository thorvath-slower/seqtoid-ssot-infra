# addons stack -- platform addons for the foundation's EKS cluster via aws-ia/eks-blueprints-addons.
# Needs helm + kubernetes providers (configured from the live cluster in main.tf) in addition to aws.
# helm pinned to v2.x: eks-blueprints-addons 1.22 uses the helm v2 provider schema.
terraform {
  required_version = ">= 1.6"
  required_providers {
    aws        = { source = "hashicorp/aws", version = ">= 5.0" }
    helm       = { source = "hashicorp/helm", version = ">= 2.12, < 3.0" }
    kubernetes = { source = "hashicorp/kubernetes", version = ">= 2.20, < 3.0" }
  }
}
