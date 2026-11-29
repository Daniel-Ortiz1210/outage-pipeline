output "name_prefix" {
  description = "Prefix used for every resource of this deployment."
  value       = local.name
}

output "kms_key_arn" {
  description = "Tenant CMK."
  value       = aws_kms_key.tenant.arn
}

output "bucket_names" {
  description = "Tenant buckets by role (raw, curated, athena-results, audit)."
  value       = { for k, b in aws_s3_bucket.this : k => b.bucket }
}

output "bucket_arns" {
  description = "Tenant bucket ARNs by role."
  value       = { for k, b in aws_s3_bucket.this : k => b.arn }
}

output "eia_secret_arn" {
  description = "Secrets Manager secret holding the EIA API key (value set out of band)."
  value       = aws_secretsmanager_secret.eia_api_key.arn
}

output "eia_secret_name" {
  description = "Name of the EIA API key secret (used by make put-secret)."
  value       = aws_secretsmanager_secret.eia_api_key.name
}

output "extract_function_name" {
  description = "Extract stage Lambda."
  value       = aws_lambda_function.extract.function_name
}

output "transform_function_name" {
  description = "Transform stage Lambda."
  value       = aws_lambda_function.transform.function_name
}

output "glue_database" {
  description = "Glue database with the curated tables."
  value       = aws_glue_catalog_database.this.name
}

output "athena_workgroups" {
  description = "Athena workgroups by persona."
  value       = { for k, w in aws_athena_workgroup.this : k => w.name }
}

output "state_machine_arn" {
  description = "Pipeline state machine (what the Operator starts)."
  value       = aws_sfn_state_machine.pipeline.arn
}

output "event_bus_name" {
  description = "Bus carrying outage.run.completed events."
  value       = aws_cloudwatch_event_bus.this.name
}

output "dlq_url" {
  description = "Dead-letter queue of failed runs."
  value       = aws_sqs_queue.dlq.url
}

output "run_events_queue_url" {
  description = "Sample subscriber queue of outage.run.completed events."
  value       = aws_sqs_queue.run_events.url
}

output "persona_role_arns" {
  description = "Roles a reviewer assumes to act as each persona."
  value       = { for k, r in aws_iam_role.persona : k => r.arn }
}

output "alerts_topic_arn" {
  description = "SNS topic receiving alarms and failed-run notifications."
  value       = aws_sns_topic.alerts.arn
}
