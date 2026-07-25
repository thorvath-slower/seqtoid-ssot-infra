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

# --- Redis -------------------------------------------------------------------
variable "redis_engine_version" {
  type    = string
  default = "7.1"
}
variable "redis_node_type" {
  type    = string
  default = "cache.t4g.micro" # lean rehearsal sizing
}
