# app-registry/outputs.tf
output "repository_url" {
  description = "Full ECR repository URL (chart image.repository)."
  value       = aws_ecr_repository.seqtoid_web.repository_url
}
output "repository_name" {
  value = aws_ecr_repository.seqtoid_web.name
}
