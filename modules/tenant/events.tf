# Messaging around the pipeline:
#   - custom event bus: outage.run.completed v1 (docs/events/run-completed.v1.json)
#   - a sample subscriber (rule -> SQS) proving another system can consume it
#   - dead-letter queue for failed runs (from the state machine and the scheduler)
#
# Queues use SQS-managed encryption (SSE-SQS): they carry run metadata (ids,
# counts, error text), never dataset contents, and it avoids a CMK key-policy
# grant to EventBridge. The tenant CMK protects the data itself.

resource "aws_cloudwatch_event_bus" "this" {
  name = "${local.name}-events"
}

# ------------------------------------------------------------------- DLQ
resource "aws_sqs_queue" "dlq" {
  name                      = "${local.name}-dlq"
  message_retention_seconds = 1209600 # 14 days, the maximum: time to diagnose and replay
  sqs_managed_sse_enabled   = true
}

data "aws_iam_policy_document" "dlq" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["sqs:*"]
    resources = [aws_sqs_queue.dlq.arn]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_sqs_queue_policy" "dlq" {
  queue_url = aws_sqs_queue.dlq.id
  policy    = data.aws_iam_policy_document.dlq.json
}

# ------------------------------------------------- sample event subscriber
resource "aws_sqs_queue" "run_events" {
  name                      = "${local.name}-run-events"
  message_retention_seconds = 345600 # 4 days
  sqs_managed_sse_enabled   = true
}

resource "aws_cloudwatch_event_rule" "run_completed" {
  name           = "${local.name}-run-completed"
  description    = "Every outage.run.completed event (success or failure) to the sample subscriber queue"
  event_bus_name = aws_cloudwatch_event_bus.this.name
  event_pattern = jsonencode({
    source        = ["outage-pipeline"]
    "detail-type" = ["outage.run.completed"]
    detail        = { version = ["1"] } # subscribers pin the contract version
  })
}

resource "aws_cloudwatch_event_target" "run_completed" {
  rule           = aws_cloudwatch_event_rule.run_completed.name
  event_bus_name = aws_cloudwatch_event_bus.this.name
  arn            = aws_sqs_queue.run_events.arn
}

data "aws_iam_policy_document" "run_events" {
  statement {
    sid       = "EventBridgeFromThisRuleOnly"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.run_events.arn]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.run_completed.arn]
    }
  }
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["sqs:*"]
    resources = [aws_sqs_queue.run_events.arn]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_sqs_queue_policy" "run_events" {
  queue_url = aws_sqs_queue.run_events.id
  policy    = data.aws_iam_policy_document.run_events.json
}
