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

# EKS managed-nodegroup name whose instances carry eks:nodegroup-name=<this>. The FIS node-terminate /
# AZ experiments target ONLY instances with this tag, and the role's terminate/stop permission is scoped
# to the same tag in lockstep. (Sandbox app nodes are a managed nodegroup, not Karpenter.)
variable "node_target_tag_key" {
  type    = string
  default = "eks:nodegroup-name"
}
variable "node_target_tag_value" {
  type    = string
  default = "seqtoid-sandbox-default"
}

# AZ interrupted by the Chaos-Gorilla experiment (one of the nodegroup's AZs).
variable "chaos_az" {
  type    = string
  default = "us-west-2a"
}

# Aurora cluster identifier for the RDS-failover experiment (ephemeral, restored from the seed -- safe
# to fail over; the app must reconnect).
variable "aurora_cluster_id" {
  type    = string
  default = "seqtoid-sandbox"
}

variable "web_5xx_threshold" {
  description = "web 5xx/min during an experiment above which the stop-condition alarm halts it."
  type        = number
  default     = 10
}
