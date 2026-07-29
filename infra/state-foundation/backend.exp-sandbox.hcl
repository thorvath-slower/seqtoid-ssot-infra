# Terraform S3 backend for the FULLY-SEPARATE experimental-sandbox (exp-sandbox) env. Same sandbox account
# (idseq-support, 941377154785) and the same state bucket as the sandbox build -- the terraform WORKSPACE
# `exp-sandbox` isolates this env's state from the `sandbox` workspace in the same bucket, so its resources
# and state are fully independent (teardown/destroy never touches sandbox). Used via:
#   terraform init -backend-config=../backend.exp-sandbox.hcl   (reconstitute selects the exp-sandbox workspace)
bucket       = "tfstate-941377154785-test"
region       = "us-west-2"
encrypt      = true
use_lockfile = true
