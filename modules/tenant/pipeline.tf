# Orchestration: one Step Functions Standard state machine per tenant
# (definition in pipeline.asl.json.tftpl), started daily by EventBridge
# Scheduler or on demand by the Operator (scripts/trigger_run.sh).
# Standard, not Express: runs are long (minutes), need exactly-once task
# semantics and a visual history for the Operator.
# Failures are caught (DLQ + FAILED event + Fail state), which makes native
# redrive useless: it would resume at the Fail state. Replays are explicit
# instead: input {run_id, resume_from: "transform"} re-runs the transform of an
# existing run from raw (scripts/replay_dlq.py --action replay).

locals {
  pipeline_name = "${local.name}-pipeline"
}

data "aws_iam_policy_document" "states_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "pipeline" {
  name               = local.pipeline_name
  assume_role_policy = data.aws_iam_policy_document.states_assume.json
}

data "aws_iam_policy_document" "pipeline" {
  #checkov:skip=CKV_AWS_111:The log-delivery actions below only accept Resource "*" (AWS requirement for Step Functions logging); they grant no data access.
  #checkov:skip=CKV_AWS_356:Same: CloudWatch Logs delivery APIs do not support resource-level permissions.
  statement {
    sid     = "InvokeStageFunctions"
    actions = ["lambda:InvokeFunction"]
    resources = [
      aws_lambda_function.extract.arn, "${aws_lambda_function.extract.arn}:*",
      aws_lambda_function.transform.arn, "${aws_lambda_function.transform.arn}:*",
    ]
  }
  statement {
    sid       = "DeadLetter"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.dlq.arn]
  }
  statement {
    sid       = "PublishRunEvents"
    actions   = ["events:PutEvents"]
    resources = [aws_cloudwatch_event_bus.this.arn]
  }
  statement {
    sid = "ExecutionLogDelivery"
    actions = [
      "logs:CreateLogDelivery", "logs:GetLogDelivery", "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery", "logs:ListLogDeliveries", "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies", "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "pipeline" {
  name   = "pipeline"
  role   = aws_iam_role.pipeline.id
  policy = data.aws_iam_policy_document.pipeline.json
}

resource "aws_cloudwatch_log_group" "pipeline" {
  #checkov:skip=CKV_AWS_338:Operational logs, 30 days by default; the execution history itself is kept by Step Functions for 90 days.
  name              = "/aws/vendedlogs/states/${local.pipeline_name}" # vendedlogs prefix avoids log resource-policy size limits
  retention_in_days = var.lambda_log_retention_days
  kms_key_id        = aws_kms_key.tenant.arn
}

resource "aws_sfn_state_machine" "pipeline" {
  #checkov:skip=CKV_AWS_284:X-Ray off (budget); each run is traceable by run_id across execution history and Lambda logs.
  name     = local.pipeline_name
  type     = "STANDARD"
  role_arn = aws_iam_role.pipeline.arn
  definition = templatefile("${path.module}/pipeline.asl.json.tftpl", {
    name           = local.name
    tenant         = var.tenant
    environment    = var.environment
    lookback_days  = var.lookback_days
    extract_arn    = aws_lambda_function.extract.arn
    transform_arn  = aws_lambda_function.transform.arn
    event_bus_name = aws_cloudwatch_event_bus.this.name
    dlq_url        = aws_sqs_queue.dlq.url
  })

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.pipeline.arn}:*"
    level                  = "ERROR"
    include_execution_data = true # payloads are ids and counts; the API key never passes through here
  }

  # Execution data is encrypted at rest with an AWS-owned key (default). A CMK
  # here would require kms grants on every principal that starts or reads a run
  # (scheduler, Operator, console) to protect only ids and counts.

  depends_on = [aws_iam_role_policy.pipeline]
}

# --------------------------------------------------------------- scheduler
data "aws_iam_policy_document" "scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name               = "${local.name}-scheduler"
  assume_role_policy = data.aws_iam_policy_document.scheduler_assume.json
}

data "aws_iam_policy_document" "scheduler" {
  statement {
    sid       = "StartPipeline"
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.pipeline.arn]
  }
  statement {
    sid       = "DeadLetter" # a schedule that can't start the run lands here
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.dlq.arn]
  }
}

resource "aws_iam_role_policy" "scheduler" {
  name   = "scheduler"
  role   = aws_iam_role.scheduler.id
  policy = data.aws_iam_policy_document.scheduler.json
}

resource "aws_scheduler_schedule" "daily" {
  #checkov:skip=CKV_AWS_297:The schedule stores only its target ARN and an empty JSON input; a CMK would add a key grant for no protected data.
  name                         = "${local.name}-daily"
  description                  = "Daily refresh: trailing ${var.lookback_days}-day window (EIA publishes with a 1-2 day lag)"
  schedule_expression          = var.schedule_expression
  schedule_expression_timezone = "UTC"
  state                        = var.schedule_enabled ? "ENABLED" : "DISABLED"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_sfn_state_machine.pipeline.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({}) # empty input = default window and all routes

    retry_policy {
      maximum_retry_attempts       = 3
      maximum_event_age_in_seconds = 3600
    }
    dead_letter_config {
      arn = aws_sqs_queue.dlq.arn
    }
  }
}
