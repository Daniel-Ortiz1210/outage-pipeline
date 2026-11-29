# Transform stage: raw pages of a run -> curated Iceberg tables via Athena MERGE.
# Code in src/outage_pipeline/transform.py. Same package as extract, own role.

locals {
  transform_name = "${local.name}-transform"
  raw_arn        = aws_s3_bucket.this["raw"].arn
  curated_arn    = aws_s3_bucket.this["curated"].arn
  results_arn    = aws_s3_bucket.this["athena-results"].arn
  glue_arns = {
    catalog  = "arn:${local.partition}:glue:${local.region}:${local.account_id}:catalog"
    database = "arn:${local.partition}:glue:${local.region}:${local.account_id}:database/${local.glue_database}"
    tables   = "arn:${local.partition}:glue:${local.region}:${local.account_id}:table/${local.glue_database}/*"
  }
}

resource "aws_cloudwatch_log_group" "transform" {
  #checkov:skip=CKV_AWS_338:Operational logs, 30 days by default (configurable). The audit record lives in the CloudTrail trails.
  name              = "/aws/lambda/${local.transform_name}"
  retention_in_days = var.lambda_log_retention_days
  kms_key_id        = aws_kms_key.tenant.arn
}

resource "aws_iam_role" "transform" {
  name               = local.transform_name
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

# Athena runs queries with the caller's permissions, so this role also holds
# what Athena needs to read staging and write Iceberg files.
data "aws_iam_policy_document" "transform" {
  statement {
    sid       = "WriteOwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.transform.arn}:*"]
  }

  # Raw is read-only for the transform. ListBucket (prefix-scoped) makes a
  # missing object a 404 instead of a 403, so "no manifest" is diagnosable.
  statement {
    sid       = "ReadRaw"
    actions   = ["s3:GetObject"]
    resources = ["${local.raw_arn}/route=*"]
  }
  statement {
    sid       = "ListRaw"
    actions   = ["s3:ListBucket"]
    resources = [local.raw_arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["route=*"]
    }
  }

  # Curated: write staging/quarantine; Athena reads staging and reads/writes
  # Iceberg data + metadata. Delete only under iceberg/ (Athena cleans up
  # files of failed or superseded writes); staging/quarantine expire by lifecycle.
  statement {
    sid       = "CuratedWorkingFiles"
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["${local.curated_arn}/staging/*", "${local.curated_arn}/quarantine/*"]
  }
  statement {
    sid       = "CuratedIcebergFiles"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
    resources = ["${local.curated_arn}/iceberg/*"]
  }
  statement {
    sid       = "ListCurated"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [local.curated_arn]
  }

  # Athena query results of the pipeline workgroup only.
  statement {
    sid       = "PipelineQueryResults"
    actions   = ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"]
    resources = ["${local.results_arn}/pipeline/*"]
  }
  statement {
    sid       = "ListPipelineQueryResults"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [local.results_arn]
  }

  statement {
    sid = "RunPipelineQueries"
    actions = [
      "athena:StartQueryExecution", "athena:GetQueryExecution",
      "athena:GetQueryResults", "athena:StopQueryExecution",
    ]
    resources = [aws_athena_workgroup.this["pipeline"].arn]
  }

  # This tenant's database only. UpdateTable: each Iceberg commit moves the
  # table's metadata pointer.
  statement {
    sid       = "TenantCatalog"
    actions   = ["glue:GetDatabase", "glue:GetTable", "glue:GetTables", "glue:UpdateTable"]
    resources = values(local.glue_arns)
  }

  statement {
    sid       = "UseTenantKeyViaS3"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
    resources = [aws_kms_key.tenant.arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${local.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "transform" {
  name   = "transform"
  role   = aws_iam_role.transform.id
  policy = data.aws_iam_policy_document.transform.json
}

resource "aws_lambda_function" "transform" {
  #checkov:skip=CKV_AWS_117:No VPC: only AWS endpoints are called; a NAT gateway would exceed the budget for no gain.
  #checkov:skip=CKV_AWS_116:Invoked synchronously by Step Functions, which owns retries and the DLQ.
  #checkov:skip=CKV_AWS_115:No reserved concurrency (low account quota); concurrency is 1 per run by design.
  #checkov:skip=CKV_AWS_173:Environment variables hold no secrets (bucket, database and workgroup names).
  #checkov:skip=CKV_AWS_272:Code signing out of scope; the package is built from the reviewed repo.
  #checkov:skip=CKV_AWS_50:X-Ray off (budget, IAM surface); runs are traced by run_id in logs and Step Functions.
  function_name    = local.transform_name
  description      = "Types, validates and dedupes a run's raw pages and MERGEs them into curated Iceberg tables"
  role             = aws_iam_role.transform.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "outage_pipeline.transform.handler"
  filename         = data.archive_file.src.output_path
  source_code_hash = data.archive_file.src.output_base64sha256
  layers           = [data.aws_ssm_parameter.powertools_layer.value]
  memory_size      = 1024 # a run's rows are held in memory to dedupe them
  timeout          = 600  # 4 MERGEs, each typically 5-20 s, plus headroom

  environment {
    variables = {
      RAW_BUCKET              = aws_s3_bucket.this["raw"].bucket
      CURATED_BUCKET          = local.curated_bucket
      GLUE_DATABASE           = aws_glue_catalog_database.this.name
      ATHENA_WORKGROUP        = aws_athena_workgroup.this["pipeline"].name
      MAX_QUARANTINE_RATIO    = tostring(var.max_quarantine_ratio)
      DEPLOYMENT              = local.name # EMF metric dimension
      POWERTOOLS_SERVICE_NAME = "outage-transform"
      POWERTOOLS_LOG_LEVEL    = "INFO"
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.transform.name
  }

  depends_on = [aws_iam_role_policy.transform]
}
