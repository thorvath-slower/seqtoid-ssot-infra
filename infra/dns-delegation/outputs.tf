# dns-delegation/outputs.tf
output "dnswriter_role_arn" {
  description = "ARN the consumer clusters' external-dns assumes (set as external_dns_assume_role_arn in the addons stack)."
  value       = aws_iam_role.dnswriter.arn
}
output "seqtoid_org_zone_id" {
  value = var.seqtoid_org_zone_id
}
