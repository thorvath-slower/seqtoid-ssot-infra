# dns-delegation/variables.tf
variable "region" {
  type    = string
  default = "us-west-2"
}

# The PROD account that owns the seqtoid.org zone. Used as a guard so this stack can never be applied
# into the wrong account by mistake (it grants write on the customer-facing DNS zone).
variable "dns_account_id" {
  type    = string
  default = "283694049553"
}

# The seqtoid.org public hosted zone (prod account). Verified 2026-07-25: Z06464922PQDH81TR7C2R.
variable "seqtoid_org_zone_id" {
  type    = string
  default = "Z06464922PQDH81TR7C2R"
}

variable "role_name" {
  type    = string
  default = "seqtoid-externaldns-dnswriter"
}

# The external-dns IRSA roles (in the consumer accounts/clusters) allowed to assume this writer role.
# Sandbox (support account) external-dns has a DETERMINISTIC role name so this ARN is stable -- see
# the addons stack (external_dns.role_name = <prefix>-<env>-external-dns, role_name_use_prefix=false).
# prod-preview is SAME-account as the zone, so it does NOT assume this role (it uses its local IRSA
# route53 grant directly) -- do not add it here.
variable "trusted_externaldns_role_arns" {
  type    = list(string)
  default = ["arn:aws:iam::941377154785:role/seqtoid-sandbox-external-dns"]
}

variable "tags" {
  type    = map(string)
  default = {}
}
