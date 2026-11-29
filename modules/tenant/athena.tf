# One Athena workgroup per caller: the pipeline itself and each query persona.
# The workgroup enforces its settings (clients can't override them), so every
# query gets: results in its own encrypted prefix, and a bytes-scanned cap
# that cancels runaway queries (the cost guardrail of Part 3).

locals {
  athena_workgroups = toset(["pipeline", "analyst", "viewer"])
}

resource "aws_athena_workgroup" "this" {
  for_each      = local.athena_workgroups
  name          = "${local.name}-${each.key}"
  description   = "Outage Pipeline ${each.key} queries for ${var.tenant} (${var.environment})"
  force_destroy = true # query history must not block destroy

  configuration {
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = true
    bytes_scanned_cutoff_per_query     = var.athena_bytes_scanned_cutoff

    engine_version {
      selected_engine_version = "Athena engine version 3" # required for Iceberg MERGE
    }

    result_configuration {
      # A prefix per workgroup lets IAM give each persona its own results only.
      output_location = "s3://${aws_s3_bucket.this["athena-results"].bucket}/${each.key}/"
      encryption_configuration {
        encryption_option = "SSE_KMS"
        kms_key_arn       = aws_kms_key.tenant.arn
      }
    }
  }
}
