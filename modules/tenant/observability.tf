# Telling a human when something is wrong (US05) and showing how runs go.
#   - SNS topic (tenant CMK) with the alert emails
#   - FAILED run events -> SNS within seconds, with run_id, failed step and error
#   - CloudWatch alarms -> SNS: failed run, DLQ not empty, no successful run in
#     26 h (freshness), quarantined rows (data quality)
#   - a dashboard per tenant
# Metrics: AWS/States and AWS/SQS built-ins, plus EMF counts from the Lambdas
# (namespace OutagePipeline, dimensions deployment + route).

locals {
  alarm_prefix = "${local.name}-"
}

resource "aws_sns_topic" "alerts" {
  name              = "${local.name}-alerts"
  kms_master_key_id = aws_kms_key.tenant.arn
}

# Indexed with count, not keyed by address: addresses are sensitive and must
# not show up in plan output (which CI posts on public pull requests).
resource "aws_sns_topic_subscription" "alerts_email" {
  count     = nonsensitive(length(var.alert_emails))
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email" # each recipient must confirm the subscription email once
  endpoint  = var.alert_emails[count.index]
}

data "aws_iam_policy_document" "alerts" {
  statement {
    sid       = "CloudWatchAlarmsOfThisAccount"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
  statement {
    sid       = "FailedRunRuleOnly"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.run_failed.arn]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts.json
}

# ------------------------------------------- failed run -> email, in seconds
resource "aws_cloudwatch_event_rule" "run_failed" {
  name           = "${local.name}-run-failed"
  description    = "FAILED outage.run.completed events to the alerts topic, with the failed step and error"
  event_bus_name = aws_cloudwatch_event_bus.this.name
  event_pattern = jsonencode({
    source        = ["outage-pipeline"]
    "detail-type" = ["outage.run.completed"]
    detail        = { version = ["1"], status = ["FAILED"] }
  })
}

resource "aws_cloudwatch_event_target" "run_failed" {
  rule           = aws_cloudwatch_event_rule.run_failed.name
  event_bus_name = aws_cloudwatch_event_bus.this.name
  arn            = aws_sns_topic.alerts.arn

  input_transformer {
    input_paths = {
      run_id = "$.detail.run_id"
      step   = "$.detail.failed_step"
      error  = "$.detail.error"
      start  = "$.detail.window.start"
      end    = "$.detail.window.end"
      arn    = "$.detail.execution_arn"
    }
    input_template = "\"[${local.name}] Pipeline run FAILED at step '<step>' with <error>. run_id=<run_id>, window <start>..<end>. Execution: <arn>. What to do: RUNBOOK.md, section 'A run failed'.\""
  }
}

# ------------------------------------------------------------------ alarms
resource "aws_cloudwatch_metric_alarm" "run_failed" {
  alarm_name          = "${local.alarm_prefix}run-failed"
  alarm_description   = "A pipeline run failed. The alerts topic also got the failed step and error. RUNBOOK.md: 'A run failed'."
  namespace           = "AWS/States"
  metric_name         = "ExecutionsFailed"
  dimensions          = { StateMachineArn = aws_sfn_state_machine.pipeline.arn }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching" # no executions = nothing failed
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "dlq_not_empty" {
  alarm_name          = "${local.alarm_prefix}dlq-not-empty"
  alarm_description   = "Failed runs are waiting in the DLQ. Replay or discard them: scripts/replay_dlq.py, RUNBOOK.md: 'Messages in the DLQ'."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.dlq.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

# Catches the failure the other alarms can't: nothing ran at all (schedule
# disabled, scheduler role broken, every run stuck). 26 hourly periods = one
# daily run plus 2 h of slack; missing data counts as breaching on purpose.
resource "aws_cloudwatch_metric_alarm" "stale_data" {
  alarm_name          = "${local.alarm_prefix}no-successful-run-26h"
  alarm_description   = "No successful pipeline run in 26 hours: curated data is going stale. RUNBOOK.md: 'Data is stale'."
  namespace           = "AWS/States"
  metric_name         = "ExecutionsSucceeded"
  dimensions          = { StateMachineArn = aws_sfn_state_machine.pipeline.arn }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 26
  datapoints_to_alarm = 26
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "rows_quarantined" {
  alarm_name          = "${local.alarm_prefix}rows-quarantined"
  alarm_description   = "The transform quarantined invalid rows (below the failure threshold they are skipped, not loaded). Inspect curated quarantine/. RUNBOOK.md: 'Rows in quarantine'."
  namespace           = "OutagePipeline"
  metric_name         = "RowsQuarantined"
  dimensions          = { deployment = local.name, route = "us" }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]

  # One alarm across the three routes via metric math would hide which route;
  # national is the grain analysts and US09 depend on. Others are on the dashboard.
}

# --------------------------------------------------------------- dashboard
resource "aws_cloudwatch_dashboard" "pipeline" {
  dashboard_name = local.name
  dashboard_body = jsonencode({
    widgets = [
      {
        type = "alarm", x = 0, y = 0, width = 24, height = 3
        properties = {
          title = "Alarms"
          alarms = [
            aws_cloudwatch_metric_alarm.run_failed.arn, aws_cloudwatch_metric_alarm.dlq_not_empty.arn,
            aws_cloudwatch_metric_alarm.stale_data.arn, aws_cloudwatch_metric_alarm.rows_quarantined.arn,
          ]
        }
      },
      {
        type = "metric", x = 0, y = 3, width = 12, height = 6
        properties = {
          title  = "Runs per day"
          region = local.region
          stat   = "Sum"
          period = 86400
          metrics = [
            ["AWS/States", "ExecutionsSucceeded", "StateMachineArn", aws_sfn_state_machine.pipeline.arn, { label = "succeeded", color = "#2ca02c" }],
            [".", "ExecutionsFailed", ".", ".", { label = "failed", color = "#d62728" }],
          ]
        }
      },
      {
        type = "metric", x = 12, y = 3, width = 12, height = 6
        properties = {
          title  = "Run duration (ms)"
          region = local.region
          stat   = "Maximum"
          period = 86400
          metrics = [
            ["AWS/States", "ExecutionTime", "StateMachineArn", aws_sfn_state_machine.pipeline.arn],
          ]
        }
      },
      {
        type = "metric", x = 0, y = 9, width = 12, height = 6
        properties = {
          title  = "Rows stored in raw, per route"
          region = local.region
          stat   = "Sum"
          period = 86400
          metrics = [for r in ["us", "facility", "generator"] :
            ["OutagePipeline", "RowsStored", "deployment", local.name, "route", r, { label = r }]
          ]
        }
      },
      {
        type = "metric", x = 12, y = 9, width = 12, height = 6
        properties = {
          title  = "Rows quarantined per route / DLQ depth"
          region = local.region
          period = 3600
          metrics = concat(
            [for r in ["us", "facility", "generator"] :
              ["OutagePipeline", "RowsQuarantined", "deployment", local.name, "route", r, { label = "quarantined ${r}", stat = "Sum" }]
            ],
            [["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", aws_sqs_queue.dlq.name, { label = "DLQ messages", stat = "Maximum" }]],
          )
        }
      },
    ]
  })
}
