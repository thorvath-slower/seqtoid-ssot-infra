output "fis_role_arn" {
  value = aws_iam_role.fis.arn
}
output "stop_alarm_arn" {
  value = aws_cloudwatch_metric_alarm.web_5xx_stop.arn
}
output "experiment_template_ids" {
  description = "Run one with: aws fis start-experiment --experiment-template-id <id> (safest first: e4-terminate-node)."
  value = {
    e4_terminate_node   = aws_fis_experiment_template.terminate_one_node.id
    az_interruption     = aws_fis_experiment_template.interrupt_one_az.id
    rds_failover        = aws_fis_experiment_template.aurora_failover.id
    e7_network_latency  = aws_fis_experiment_template.ssm_network_latency.id
    e5_disk_fill        = aws_fis_experiment_template.ssm_disk_fill.id
  }
}
