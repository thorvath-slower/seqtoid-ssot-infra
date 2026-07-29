# state-foundation/workflows/outputs.tf
output "swipe_app_name" {
  value = local.app_name
}
output "workflows_bucket" {
  value = aws_s3_bucket.workflows.bucket
}

# swipe names its state machines <app_name>-<key>-wdl (+ an always-present "default" single-WDL machine
# for consensus-genome / AMR / long-read). The app consumes these as SFN_*_ARN via Chamber. Constructed
# from the deterministic naming because the vendored swipe module does not export them (a fork
# improvement to upstream later); the chamber-seed step points the app's SFN_*_ARN keys at these.
output "sfn_arns" {
  value = {
    "short-read-mngs" = "arn:${local.partition}:states:${var.region}:${local.account_id}:stateMachine:${local.app_name}-short-read-mngs-wdl"
    "default"         = "arn:${local.partition}:states:${var.region}:${local.account_id}:stateMachine:${local.app_name}-default-wdl"
  }
}
