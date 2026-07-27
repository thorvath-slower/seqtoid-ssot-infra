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

# The swipe namespace = the app's HARDCODED expectation. db:seed (lib/seed_resources/app_configs.rb)
# builds the pipeline SFN ARNs as arn:...:stateMachine:idseq-swipe-<env>-{short-read-mngs,default}-wdl,
# so the swipe state machines MUST be named idseq-swipe-<env>-* or dispatch hits StateMachineDoesNotExist
# (#385). Empty -> idseq-swipe-<env>. The fresh-seqtoid rename (seqtoid-swipe-*) requires a matching
# db:seed change in the app first.
variable "swipe_app_name" {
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
