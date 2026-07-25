# The seqtoid-web image registry is PERSISTENT -- it holds the app image across reconstitute cycles,
# so it is NOT part of the foundation (which is torn down + rebuilt). Own state key; reuse the support
# account's state bucket. Default workspace on purpose (not the reconstitute `sandbox` workspace) --
# this resource is not spun up/down with the env.
#
#   terraform init -backend-config=../state-foundation/backend.sandbox.hcl
terraform {
  backend "s3" {
    key = "app-registry/terraform.tfstate"
  }
}
