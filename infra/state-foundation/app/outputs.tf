# state-foundation/app/outputs.tf
output "app_irsa_role_arn" {
  description = "IRSA role ARN -- set as serviceAccount.roleArn in the seqtoid-web chart values."
  value       = aws_iam_role.app.arn
}
output "app_irsa_role_name" {
  value = aws_iam_role.app.name
}
output "samples_bucket" {
  description = "S3 samples bucket name (also written to Chamber as SAMPLES_BUCKET_NAME)."
  value       = aws_s3_bucket.samples.bucket
}
output "chamber_service" {
  description = "Chamber service the app reads (SSM path /<chamber_service>/*)."
  value       = local.chamber_service
}
output "chamber_ssm_prefix" {
  value = local.chamber_prefix
}
output "app_namespace" {
  value = local.app_namespace
}
