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
