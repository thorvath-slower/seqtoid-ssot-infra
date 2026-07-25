# app-registry/variables.tf
variable "region" {
  type    = string
  default = "us-west-2"
}

# Guard: this persistent registry belongs in the support (sandbox rehearsal) account. allowed_account_ids
# fails closed if pointed elsewhere.
variable "account_id" {
  type    = string
  default = "941377154785"
}

# Simple repo name (account-scoped) -- matches the chart values' image.repository (941377154785.dkr.ecr.
# us-west-2.amazonaws.com/seqtoid-web) and dev's convention (491013321714.dkr.ecr.../seqtoid-web).
variable "repository_name" {
  type    = string
  default = "seqtoid-web"
}
