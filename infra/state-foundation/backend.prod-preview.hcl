# Terraform S3 backend for prod-preview -- REUSES the EXISTING prod state bucket. Verified read-only
# 2026-07-25: the prod account's state bucket is `tfstate-283694049553` (fogg-style naming, NOT the
# `czid-tfstate-<acct>-<region>` bootstrap-module convention), region us-west-2, encrypted SSE-S3
# (AES256, NO customer KMS), and there is NO DynamoDB lock table -> S3 NATIVE locking (use_lockfile,
# Terraform >= 1.10; we run 1.15). Existing prod state lives under terraform/idseq/.
#
# prod-preview isolates via a DISTINCT terraform WORKSPACE `prod-preview`, so it never reads or writes
# the existing prod state. Do NOT bootstrap a parallel czid-tfstate bucket -- reuse this one.
#
# Used via: terraform init -backend-config=../backend.prod-preview.hcl
bucket       = "tfstate-283694049553"
region       = "us-west-2"
encrypt      = true
use_lockfile = true
