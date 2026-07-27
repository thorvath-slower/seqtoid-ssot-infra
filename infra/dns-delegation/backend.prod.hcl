# Terraform S3 backend for the DNS-delegation stack -- lives in the PROD account (283694049553),
# because that is where the seqtoid.org hosted zone is. REUSES the existing prod state bucket
# tfstate-283694049553 (same one prod-preview uses; SSE-S3 AES256, S3-native locking, NO DynamoDB),
# with its OWN key so it never touches existing prod state (terraform/idseq/...).
#
#   terraform init -backend-config=backend.prod.hcl
bucket       = "tfstate-283694049553"
region       = "us-west-2"
encrypt      = true
use_lockfile = true
