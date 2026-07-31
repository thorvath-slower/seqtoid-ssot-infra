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
# Route53 hosted-zone ARNs the external-dns IRSA policy is scoped to. Defaults to the seqtoid.org zone
# (Z06464922...). For a SAME-account env (prod-preview lives in the DNS-owner account) this is the real
# grant. For a CROSS-account env (sandbox) it is inert -- the real write happens via the assumed prod
# role -- but scoping it to the target zone still documents intent. Route53 ARNs carry no account id.
variable "external_dns_zone_arns" {
  type    = list(string)
  default = ["arn:aws:route53:::hostedzone/Z06464922PQDH81TR7C2R"]
}

# --- external-dns DNS config + cross-account wiring --------------------------------------------
# The zone external-dns manages records under, and the specific zone id to restrict to.
variable "external_dns_domain" {
  type    = string
  default = "seqtoid.org"
}
variable "external_dns_zone_id_filters" {
  type    = list(string)
  default = ["Z06464922PQDH81TR7C2R"] # the seqtoid.org zone (in the prod account)
}

# Cross-account: the writer role external-dns assumes in the DNS-owner (prod) account. Empty => SAME
# account as the zone (prod-preview) => external-dns uses its local IRSA route53 grant directly, no
# assume. Set (sandbox) => external-dns assumes this role; created by infra/dns-delegation (HELD).
variable "external_dns_assume_role_arn" {
  type    = string
  default = "arn:aws:iam::283694049553:role/seqtoid-externaldns-dnswriter"
}

# TXT ownership registry id -- MUST be distinct per cluster so multiple external-dns instances sharing
# the seqtoid.org zone never fight over each other's records. Empty => <name_prefix>-<environment>.
variable "external_dns_txt_owner_id" {
  type    = string
  default = ""
}

# upsert-only: external-dns NEVER deletes records it did not create. Essential here -- the seqtoid.org
# zone is SHARED (it also holds the support page's helpcenter.sandbox record + other prod records).
variable "external_dns_policy" {
  type    = string
  default = "upsert-only"
}

# Karpenter (prod-preview only). false (default) = the env keeps the foundation managed nodegroup +
# cluster-autoscaler ONLY, so dev/staging/sandbox/prod create nothing new here (zero plan-diff). true
# (prod-preview) installs the Karpenter controller + its IRSA, the node IAM role + instance profile, and
# the SQS interruption queue + EventBridge rules -- so Karpenter can provision right-sized app nodes on
# demand and consolidate empty ones to ZERO. The NodePool + EC2NodeClass CRs (what it provisions) are
# applied via Argo from the deploy repo (cypherid-web-infra).
variable "enable_karpenter" {
  type    = bool
  default = false
}
