variable "region" {
  type    = string
  default = "us-west-2"
}
# The foundation cluster is <name_prefix>-<environment> (e.g. seqtoid-sandbox). Passed by
# env-reconstitute so this stack targets the same cluster the foundation created.
variable "name_prefix" {
  type    = string
  default = "seqtoid"
}
variable "environment" {
  type    = string
  default = "sandbox"
}
# Route53 hosted-zone ARNs external-dns may manage. Default = all zones in the account; narrow to the
# env's own zone(s) for least privilege once known.
variable "external_dns_zone_arns" {
  type    = list(string)
  default = ["arn:aws:route53:::hostedzone/*"]
}
