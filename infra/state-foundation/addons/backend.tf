# Separate state key from the foundation, same bucket (env-reconstitute passes -backend-config with
# the per-env backend.<env>.hcl, and selects the <env> workspace).
terraform {
  backend "s3" {
    key = "addons/terraform.tfstate"
    # bucket / region / use_lockfile come from -backend-config=<backend.<env>.hcl>
  }
}
