# Terraform S3 backend for the FRESH SEQTOID staging env (staging account 030998640247). The terraform
# WORKSPACE `staging` isolates this env's state, so its resources are fully independent of the LIVE legacy
# staging in the same account (10.20 + 10.131 VPCs, czid-* resources) -- that legacy is NOT in this state,
# so a reconstitute teardown/destroy can never touch it. Bucket already exists in the account. Used via:
#   terraform init -backend-config=../backend.staging.hcl   (reconstitute selects the staging workspace)
bucket       = "tfstate-030998640247"
region       = "us-west-2"
encrypt      = true
use_lockfile = true
