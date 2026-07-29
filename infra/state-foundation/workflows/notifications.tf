# =============================================================================
# notifications.tf -- route SFN execution-status changes to the web app's shoryuken queue.
#
# seqtoid-web's HandleSfnNotifications shoryuken worker POLLS the app-stack SQS queue
# (<name_prefix>-swipe-<env>-web-sfn-notifications-queue -- created + IRSA-granted in state-foundation/app,
# pointed at by Chamber SFN_NOTIFICATIONS_QUEUE_ARN) for pipeline run-status updates. Nothing SENDS to it
# without this wiring, so runs would never post status back (the resque result/pipeline monitors still
# poll, but the notification fast-path was dead).
#
# An EventBridge rule matches "Step Functions Execution Status Change" for THIS pipeline's state machines
# and targets that queue DIRECTLY (no SNS hop): the worker parses the raw EventBridge event body and also
# handles an SNS "Message" envelope, so either delivery works -- direct SQS is simpler. We watch BOTH the
# generic single-WDL machine AND the multi-stage short-read-mngs machine, so mngs run-status events are
# captured too (swipe's own built-in notifications watch only the single-WDL machine).
#
# The queue name/URL are CONSTRUCTED (not a data source) so a plan before the app stack exists does not
# fail; the app stack applies before this one in the reconstitute FORWARD order, so at apply time the
# queue is present. The app-stack queue is SSE-SQS (SQS-managed), so EventBridge needs no extra KMS grant.
# =============================================================================
locals {
  # The app-stack notifications queue (state-foundation/app names it by name_prefix, NOT by
  # deployment_environment -- it predates + is independent of the pipeline's DE isolation).
  notifications_queue_name = "${var.name_prefix}-swipe-${var.environment}-web-sfn-notifications-queue"
  notifications_queue_arn  = "arn:${local.partition}:sqs:${var.region}:${local.account_id}:${local.notifications_queue_name}"
  notifications_queue_url  = "https://sqs.${var.region}.amazonaws.com/${local.account_id}/${local.notifications_queue_name}"

  # This pipeline's SFN state machines (swipe names them <app_name>-<wdl>). app_name carries the
  # deployment_environment isolation (idseq-swipe-<DE>), so these match db:seed's ARNs + the app's
  # SFN AppConfig exactly.
  sfn_state_machine_arns = [
    "arn:${local.partition}:states:${var.region}:${local.account_id}:stateMachine:${local.app_name}-default-wdl",
    "arn:${local.partition}:states:${var.region}:${local.account_id}:stateMachine:${local.app_name}-short-read-mngs-wdl",
  ]
}

resource "aws_cloudwatch_event_rule" "sfn_state_change" {
  name        = "${local.app_name}-sfn-state-change"
  description = "Route SFN execution status changes for ${local.app_name} to the web app's notifications queue."
  event_pattern = jsonencode({
    source      = ["aws.states"]
    detail-type = ["Step Functions Execution Status Change"]
    detail = {
      stateMachineArn = local.sfn_state_machine_arns
    }
  })
  tags = local.tags
}

resource "aws_cloudwatch_event_target" "sfn_state_change_to_sqs" {
  rule      = aws_cloudwatch_event_rule.sfn_state_change.name
  target_id = "web-sfn-notifications-queue"
  arn       = local.notifications_queue_arn
}

# Allow EventBridge to SendMessage to the app-stack queue, scoped to exactly this rule.
data "aws_iam_policy_document" "notifications_queue" {
  statement {
    sid       = "AllowEventBridgeSend"
    effect    = "Allow"
    actions   = ["sqs:SendMessage"]
    resources = [local.notifications_queue_arn]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.sfn_state_change.arn]
    }
  }
}

resource "aws_sqs_queue_policy" "notifications" {
  queue_url = local.notifications_queue_url
  policy    = data.aws_iam_policy_document.notifications_queue.json
}
