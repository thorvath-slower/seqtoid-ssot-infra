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
