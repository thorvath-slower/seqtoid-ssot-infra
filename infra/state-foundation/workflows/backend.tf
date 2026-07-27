# state-foundation/workflows/backend.tf
# Own state key in the shared per-account bucket; wired by env-reconstitute via -backend-config.
terraform {
  backend "s3" {
    key = "workflows/terraform.tfstate"
  }
}
