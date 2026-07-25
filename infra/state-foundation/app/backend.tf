# state-foundation/app/backend.tf
# Own state key in the shared per-account bucket (same convention as foundation/data/addons).
# Wired by env-reconstitute via -backend-config=<backend.<env>.hcl>.
terraform {
  backend "s3" {
    key = "app/terraform.tfstate"
  }
}
