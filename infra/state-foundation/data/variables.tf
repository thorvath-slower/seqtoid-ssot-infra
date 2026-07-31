variable "region" {
  type    = string
  default = "us-west-2"
}
# The foundation is <name_prefix>-<environment> (e.g. seqtoid-sandbox); this stack looks up its VPC,
# private subnets, and app KMS key by those names.
variable "name_prefix" {
  type    = string
  default = "seqtoid"
}
variable "environment" {
  type    = string
  default = "sandbox"
}

# --- Aurora MySQL 8 (the app HARD-REQUIRES MySQL 8: ROW_NUMBER) ---------------
variable "db_name" {
  type    = string
  default = "idseq"
}
variable "db_username" {
  type    = string
  default = "idseqmaster"
}
variable "db_engine_version" {
  type    = string
  default = "8.0.mysql_aurora.3.10.3" # matches the legacy sandbox Aurora
}
variable "db_instance_class" {
  type    = string
  default = "db.t3.medium" # lean, single instance for a rehearsal env
}
variable "db_instance_count" {
  type    = number
  default = 1
}
# Restore Aurora FROM a snapshot (with data) instead of creating an empty cluster. Empty -> fresh empty
# cluster (migrate builds the schema). Set -> the cluster is restored from this snapshot, carrying its
# schema + reference data (taxon_lineages, app_configs, host_genomes), avoiding a multi-hour rebuild.
# Same-account snapshots restore directly; cross-account encrypted snapshots need the KMS key shared +
# a copy first. On restore, RDS uses the snapshot's database_name + master_username (see main.tf).
variable "db_snapshot_identifier" {
  type    = string
  default = ""
}

# --- OpenSearch (taxon heatmap) ----------------------------------------------
# Matches the legacy/dev heatmap domains (OpenSearch_2.7, t3.small.search) for app + snapshot-restore
# compatibility. Empty engine -> domain not created (defer). Single node by default (lean rehearsal).
variable "opensearch_enabled" {
  type    = bool
  default = true
}

# Whether THIS (data) stack owns the OpenSearch heatmap domain. Default true keeps the historical
# behavior for any env whose domain still lives here. Set false for envs that moved the domain to the
# dedicated persistent `search` stack (sandbox reconstitute: the reconstitute passes this so the fast
# path can keep the domain + its index up across an ephemeral data re-spin). When false, data/ manages
# only Aurora + Redis; search/ owns the domain (same name, so chamber-seed resolves it unchanged).
variable "manage_opensearch" {
  type    = bool
  default = true
}
variable "opensearch_engine_version" {
  type    = string
  default = "OpenSearch_2.7"
}
variable "opensearch_instance_type" {
  type    = string
  default = "t3.small.search"
}
variable "opensearch_instance_count" {
  type    = number
  default = 1
}
variable "opensearch_volume_gb" {
  type    = number
  default = 16
}

# --- Redis -------------------------------------------------------------------
variable "redis_engine_version" {
  type    = string
  default = "7.1"
}
variable "redis_node_type" {
  type    = string
  default = "cache.t4g.micro" # lean rehearsal sizing
}

# --- HA / autoscaling profile (prod-preview only) ----------------------------
# Empty (the default) = LEAN: single-AZ, fixed-size provisioned Aurora + single-node Redis. dev / staging /
# sandbox / prod leave this unset, so every gate below is off and their plans are UNCHANGED (zero diff).
# A non-empty profile -- ONLY prod-preview sets ha_profile=multi-region -- turns on demand-driven, failover-
# resilient sizing: Aurora Serverless v2 (ACUs autoscale aurora_min_acu -> aurora_max_acu with load) across
# >=2 instances that RDS spreads over different AZs (automatic writer failover), and a multi-AZ Redis
# replication group with automatic failover. NOTE: deliberately NO deletion-protection / final snapshots --
# prod-preview is a rehearsal that reconstitutes (teardown must succeed); those are real-prod concerns, and
# real prod is a separate static site NOT managed by this stack.
variable "ha_profile" {
  type    = string
  default = ""
}
variable "aurora_min_acu" {
  description = "Aurora Serverless v2 scale-down floor (ACU). Used only when ha_profile != \"\"."
  type        = number
  default     = 0.5
}
variable "aurora_max_acu" {
  description = "Aurora Serverless v2 scale-up ceiling (ACU). Used only when ha_profile != \"\"."
  type        = number
  default     = 16
}
