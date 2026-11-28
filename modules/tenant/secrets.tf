# EIA API key. Terraform creates only the empty container: there is
# deliberately no aws_secretsmanager_secret_version resource, so the value is
# never in code, plan output or state. The Platform Engineer loads it out of
# band (`make put-secret TENANT=...`, reading from a git-ignored .env via
# stdin), and the extractor reads it at runtime by ARN.

resource "aws_secretsmanager_secret" "eia_api_key" {
  name        = "${local.name}/eia-api-key"
  description = "EIA Open Data API key for ${local.name}. Value set out of band, never via Terraform."
  kms_key_id  = aws_kms_key.tenant.arn

  # 0 = delete immediately on destroy. With the default (30 days) the name stays
  # reserved and a destroy + redeploy fails with "secret scheduled for deletion".
  recovery_window_in_days = 0
}
