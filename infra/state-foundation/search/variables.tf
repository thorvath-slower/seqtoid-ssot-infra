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

# --- HA profile (prod-preview only) ------------------------------------------
# Empty (default) = LEAN: single-node domain, one AZ, no dedicated masters. dev/staging/sandbox/prod leave
# this unset, so the gates below are off and their domains are UNCHANGED (zero plan-diff -- they run
# opensearch_instance_count=1). A non-empty profile (prod-preview sets ha_profile=multi-region) turns on a
# zone-aware multi-AZ data tier + dedicated master quorum so the domain survives an AZ loss. NOTE: OpenSearch
# cannot scale to zero (the one always-on component in prod-preview's otherwise scale-to-zero footprint);
# an idled prod-preview either keeps this domain warm or is torn down.
variable "ha_profile" {
  type    = string
  default = ""
}
variable "opensearch_ha_instance_type" {
  description = "Data-node type when ha_profile is set (non-burstable; t2/t3 don't support Auto-Tune)."
  type        = string
  default     = "m6g.large.search"
}
variable "opensearch_ha_instance_count" {
  description = "Data-node count when ha_profile is set (>=2, spread across AZs for zone awareness)."
  type        = number
  default     = 2
}
variable "opensearch_ha_master_type" {
  description = "Dedicated master type when ha_profile is set."
  type        = string
  default     = "m6g.large.search"
}
variable "opensearch_ha_master_count" {
  description = "Dedicated master count when ha_profile is set (3 = quorum that survives one master loss)."
  type        = number
  default     = 3
}
