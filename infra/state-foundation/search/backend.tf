terraform {
  backend "s3" {
    key = "search/terraform.tfstate"
    # bucket / region / use_lockfile from -backend-config=<backend.<env>.hcl>
  }
}
