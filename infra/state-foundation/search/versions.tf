# search stack -- the OpenSearch heatmap domain, split out of `data` so it can live in the PERSISTENT
# tier of the reconstitute (its ~15m creation + 2.55M-doc index survive an ephemeral data/app/workflows
# re-spin). VPC-attached, so it lives alongside `foundation` (the VPC stays up in the fast/mode-B path).
terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = { source = "hashicorp/aws", version = ">= 5.0" }
  }
}
