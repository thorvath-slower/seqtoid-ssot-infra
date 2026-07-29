# state-foundation/workflows/variables.tf
variable "region" {
  type    = string
  default = "us-west-2"
}
variable "name_prefix" {
  type    = string
  default = "seqtoid"
}
variable "environment" {
  type    = string
  default = "sandbox"
}

# The swipe namespace. db:seed builds the pipeline SFN ARNs as
# arn:...:stateMachine:<swipe_app_name>-{short-read-mngs,default}-wdl (seqtoid-web derives swipe_app_name
# from ENV[SWIPE_APP_NAME], default idseq-swipe-<env>), and idseq_utils/_run_chunk hardcodes the aligner
# job definition as f"idseq-swipe-{DEPLOYMENT_ENVIRONMENT}-main". So the swipe app_name MUST keep the
# literal idseq-swipe- prefix -- renaming it (e.g. seqtoid-swipe-*) breaks the aligner job-def lookup.
# Isolation from a live legacy idseq-swipe-<env> in the SAME account is therefore done by making
# DEPLOYMENT_ENVIRONMENT unique (see deployment_environment below), NOT by renaming the prefix.
# Empty -> idseq-swipe-<deployment_environment>. Override only for a bespoke namespace.
variable "swipe_app_name" {
  type    = string
  default = ""
}

# The pipeline's "deployment environment" identity. idseq_utils/_run_chunk (the non-host-alignment
# fan-out) hardcodes BOTH names off it: job_definition = f"idseq-swipe-{DEPLOYMENT_ENVIRONMENT}-main"
# and job_queue = f"idseq-{DEPLOYMENT_ENVIRONMENT}-{aligner}-{SPOT|EC2}-normal". Blank -> environment
# (unchanged for dev/sandbox, where idseq-swipe-<env> does not collide). Set to a UNIQUE token (e.g.
# seqtoid-staging) when a LIVE legacy idseq-swipe-<env>/idseq-<env>-* exists in the same account (the
# staging account: Jay's czid-staging owns idseq-swipe-staging-* + idseq-staging-{diamond,minimap2}-*),
# so this pipeline's swipe app_name (idseq-swipe-<deployment_environment>), state machines, aligner
# queues, lambdas, roles + SGs are all uniquely named. Must match the app's Chamber SWIPE_APP_NAME
# (=idseq-swipe-<deployment_environment>) so dispatch targets these state machines, not the legacy ones.
variable "deployment_environment" {
  type    = string
  default = ""
}

# AWS Batch compute sizing. Lean for a rehearsal: spot floor 0 (scale to zero when idle == ~free),
# a modest ceiling. Real metagenomics stages need big-memory r5d instances -- raise the ceiling +
# stage_memory to run full-size samples.
variable "spot_min_vcpus" {
  type    = number
  default = 0
}
variable "spot_max_vcpus" {
  type    = number
  default = 64
}
variable "on_demand_max_vcpus" {
  type    = number
  default = 64
}
variable "batch_ec2_instance_types" {
  type    = list(string)
  default = ["r5d"]
}

# Reference-data buckets the Batch jobs READ (pre-built NT/NR + taxon slices, reused in place). Mirrors
# the app stack's reference_bucket_names.
variable "reference_bucket_names" {
  type    = list(string)
  default = ["seqtoid-public-references", "cypherid-public-references-dev-941377154785"]
}

# Foundation env to READ (VPC / subnets / app KMS / samples bucket) when it differs from this pipeline's
# own environment. Blank -> use environment. Set to the shared env (e.g. "sandbox") for a disposable chaos
# copy (environment=sandbox-chaos) so it reuses the sandbox foundation while naming its pipeline *-chaos-*.
variable "foundation_env" {
  type    = string
  default = ""
}
