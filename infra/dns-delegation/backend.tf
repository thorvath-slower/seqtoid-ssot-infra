# state-foundation-adjacent, but this stack lives in the PROD account (that is where seqtoid.org is).
terraform {
  backend "s3" {
    key = "dns-delegation/terraform.tfstate"
  }
}
