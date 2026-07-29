# Bootstrapping the SANDBOX state backend (account 941377154785)

> UPDATE 2026-07-25 (read-only survey): a state bucket ALREADY EXISTS in the sandbox account --
> `tfstate-941377154785-test` (us-west-2, SSE-S3/AES256, no DynamoDB lock, currently empty). We REUSE
> it (see ../backend.sandbox.hcl with `use_lockfile = true`) rather than run this bootstrap module, so
> the steps below are NOT needed for sandbox. Same for prod (`tfstate-283694049553`). This runbook is
> retained only for a genuinely fresh account with no state bucket at all.

The `bootstrap/` module is account-agnostic: it names the state bucket deterministically from the
caller's account (`czid-tfstate-<account>-<region>`), so "bootstrap sandbox" = run this module
while authenticated to the sandbox account. No code change. It creates the S3 state bucket + KMS
key + `czid-tfstate-locks` DynamoDB table that the sandbox foundation/consumers stacks then use.

This is the chicken-and-egg step: the bucket cannot store its own creation state until it exists,
so bootstrap runs with a LOCAL backend, once, first.

## Steps

1. Authenticate to sandbox and CONFIRM the account (no cross-account, ever):

   ```bash
   export AWS_PROFILE=idseq-support AWS_REGION=us-west-2
   aws sts get-caller-identity --query Account --output text    # must print 941377154785
   ```

2. Apply the bootstrap module (local backend):

   ```bash
   cd infra/state-foundation/bootstrap
   terraform init            # local backend
   terraform plan            # review: S3 state bucket + logs bucket + KMS + lock table
   terraform apply           # creates them in 941377154785
   ```

3. Fill `backend.sandbox.hcl` from the outputs:

   ```bash
   terraform output -raw kms_key_arn      # -> paste into ../backend.sandbox.hcl kms_key_id
   terraform output -raw state_bucket     # sanity: czid-tfstate-941377154785-us-west-2
   terraform output -raw lock_table       # sanity: czid-tfstate-locks
   ```

   Edit `infra/state-foundation/backend.sandbox.hcl`, replacing `REPLACE_AFTER_BOOTSTRAP` in
   `kms_key_id` with the real key ARN.

4. (Optional) migrate this bootstrap stack's own state into the bucket -- add the `backend "s3"`
   block and `terraform init -migrate-state`. Not required; the bootstrap stack can stay local.

## After this

The sandbox state backend exists. The env-reconstitute provision/teardown stages init the
foundation + consumers stacks with `-backend-config=<backend.sandbox.hcl>` (resolved from
`sandbox.backend_hcl` in `env-reconstitute/config/envs.conf`) in a `sandbox` workspace, so sandbox
state is fully self-contained in 941377154785 -- no coupling to dev.

Remaining sandbox pre-flight (see env-reconstitute/README.md): non-overlapping VPC CIDR (dev is
10.132/16), confirm the consumers stack name-spaces its global-unique S3 buckets by env/account, a
seqtoid-web image in sandbox ECR, and the `apps/sandbox` app-of-apps root (already drafted at
cypherid-web-infra/deploy/argocd/bootstrap/root-app-sandbox.yaml).
