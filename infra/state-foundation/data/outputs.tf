# Consumed by the app layer (chamber/SSM: RDS_ADDRESS, DB_NAME, DB_USERNAME + the DB secret; the
# Redis endpoint). Wiring those params from these outputs is a later app-layer step.
output "db_cluster_endpoint" {
  description = "Aurora writer endpoint (RDS_ADDRESS)."
  value       = aws_rds_cluster.aurora.endpoint
}
output "db_reader_endpoint" {
  description = "Aurora reader endpoint."
  value       = aws_rds_cluster.aurora.reader_endpoint
}
output "db_name" {
  value = aws_rds_cluster.aurora.database_name
}
output "db_username" {
  value = aws_rds_cluster.aurora.master_username
}
output "db_master_secret_arn" {
  description = "Secrets Manager ARN of the RDS-managed master password."
  value       = aws_rds_cluster.aurora.master_user_secret[0].secret_arn
}
output "redis_primary_endpoint" {
  description = "Redis primary endpoint (REDIS host)."
  value       = aws_elasticache_replication_group.redis.primary_endpoint_address
}
output "opensearch_endpoint" {
  description = "OpenSearch heatmap domain VPC endpoint (ES_ADDRESS / HEATMAP_ES_ADDRESS). Empty when the domain is owned by the search stack (manage_opensearch=false); chamber-seed resolves it by domain name."
  value       = var.opensearch_enabled && var.manage_opensearch ? aws_opensearch_domain.heatmap[0].endpoint : ""
}
output "opensearch_domain_name" {
  value = var.opensearch_enabled && var.manage_opensearch ? aws_opensearch_domain.heatmap[0].domain_name : ""
}
