# state-foundation/app/variables.tf
variable "region" {
  type    = string
  default = "us-west-2"
}

# name_prefix + environment compose the foundation name (<prefix>-<env> = seqtoid-sandbox), which the
# data sources use to find the cluster / VPC / KMS / data-layer, and which names the app IRSA role.
variable "name_prefix" {
  type    = string
  default = "seqtoid"
}

variable "environment" {
  type    = string
  default = "sandbox"
}

# Kubernetes namespace the seqtoid-web release deploys into (apps/<env> -> seqtoid-<env>). The IRSA
# trust policy is scoped to service accounts in THIS namespace.
variable "app_namespace" {
  type    = string
  default = "" # empty -> computed as seqtoid-<environment>
}

# The app's Kubernetes service account name. The chart renders it from
# "<project>-<environment>-<chart>" (helm fullname) and annotates it with the IRSA role. Left as a
# StringLike suffix match by default (see main.tf) so the trust survives the project-prefix (czid vs
# seqtoid) not being finalised in the chart values yet; set an exact name to tighten.
variable "service_account_name" {
  type    = string
  default = "" # empty -> StringLike "*seqtoid-web" within app_namespace
}

# Chamber service the app entrypoint reads (`chamber exec idseq-<env>-web`). Its SSM parameter path
# is /<chamber_service>/* -- this stack writes the app's runtime config there and the IRSA role is
# granted read on exactly that path. Matches the chart's seqtoid-web.chamberService helper default.
variable "chamber_service" {
  type    = string
  default = "" # empty -> idseq-<environment>-web
}

# Aurora database name + master user (must match the data stack: db_name / db_username there).
variable "db_name" {
  type    = string
  default = "idseq"
}

variable "db_username" {
  type    = string
  default = "idseqmaster"
}

# Extra Step Functions state-machine ARNs the app may start (pipeline dispatch). Default grants the
# whole env's namespace; the real SFN ARNs live in workflow-infra and may not exist during a lean
# rehearsal (IRSA grants do not require the resource to exist). Tighten once the SFNs are known.
variable "extra_tags" {
  type    = map(string)
  default = {}
}

# Reference-data buckets the app + pipeline READ (the pre-built NT/NR indexes + taxon-lineage slices --
# reused in place, never rebuilt). Default = the same-account seqtoid/cypherid reference buckets. Grant
# read here so taxon-load + Batch jobs can pull the reference data. Cross-account reference buckets (e.g.
# prod's czid-public-references) additionally need a bucket policy on the owning side.
variable "reference_bucket_names" {
  type    = list(string)
  default = ["seqtoid-public-references", "cypherid-public-references-dev-941377154785"]
}

# S3 bulk-import SOURCE buckets the web role may LIST + READ for the samples_controller#bulk_import flow
# (users point the "S3" upload tab at a path in one of these). Mirrors dev's seqtoid-web-dev-app allowlist,
# which is why S3 import works on dev. Cross-account buckets here ALSO need a bucket policy on the owning
# side granting this account (seqtoid-sandbox lives in the sandbox account 941377154785 and grants dev's
# account today -- the staging/prod-preview account must be added there too).
variable "import_source_bucket_names" {
  type    = list(string)
  default = ["seqtoid-sandbox"]
}

# Allowed origin for the samples-bucket CORS (browser upload). Default "*" (unchanged for an env that does
# not pass one); reconstitute passes the env's own host (smoke_url) to scope it, mirroring dev.
variable "cors_allowed_origin" {
  type    = string
  default = "*"
}
