# Terraform S3 backend for the fresh SEQTOID sandbox build. Verified read-only 2026-07-25: the sandbox
# account (idseq-support, 941377154785) already has an EMPTY state bucket `tfstate-941377154785-test`
# (us-west-2, SSE-S3/AES256, no DynamoDB lock -> S3 native locking, currently 0 keys). Reuse it -- no
# need to bootstrap a parallel czid-tfstate bucket (the bootstrap-module convention differs from what
# these accounts actually use).
#
# NOTE the `-test` suffix: prod's bucket is `tfstate-283694049553` (no suffix), so the canonical name
# here would be `tfstate-941377154785`. Reusing the existing `-test` bucket is fine for a rehearsal env;
# rename/recreate to the canonical name later if desired (a deliberate, separate change).
#
# The `sandbox` terraform WORKSPACE isolates this build's state from anything else in the bucket.
# Used via: terraform init -backend-config=../backend.sandbox.hcl
bucket       = "tfstate-941377154785-test"
region       = "us-west-2"
encrypt      = true
use_lockfile = true
