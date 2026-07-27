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
