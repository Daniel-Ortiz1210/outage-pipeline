# Extract stage: one invocation per route (the state machine fans out in
# Part 2's orchestration). Code in src/outage_pipeline/extract.py.

locals {
  extract_name = "${local.name}-extract"
}

# The package is just src/: the code has no runtime dependencies (stdlib HTTP,
# boto3 from the runtime, Powertools from the AWS-managed layer below).
data "archive_file" "src" {
  type        = "zip"
  source_dir  = "${path.module}/../../src"
  output_path = "${path.root}/.build/${local.name}-src.zip"
  excludes    = ["**/__pycache__/**", "**/*.pyc"]
}

# Pinned Powertools version, resolved to the layer ARN of the current region
# from AWS's public SSM parameters. Pinned (not "latest") so a new release
# never shows up as drift in plan.
data "aws_ssm_parameter" "powertools_layer" {
  name = "/aws/service/powertools/python/arm64/python3.13/${var.powertools_version}"
}

# Created here rather than by Lambda on first run, so it has a retention period,
# is encrypted with the tenant key and is deleted by destroy.
resource "aws_cloudwatch_log_group" "extract" {
  #checkov:skip=CKV_AWS_338:Operational logs, 30 days by default (configurable). The audit record lives in the CloudTrail trails (90 days); a year of debug logs only adds cost.
  name              = "/aws/lambda/${local.extract_name}"
  retention_in_days = var.lambda_log_retention_days
  kms_key_id        = aws_kms_key.tenant.arn
}

# ------------------------------------------------------------------ IAM role
data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
    condition { # only Lambda functions of this account can use the role
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "extract" {
  name               = local.extract_name
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

# Exactly what extract.py does, nothing more.
data "aws_iam_policy_document" "extract" {
  statement {
    sid       = "WriteOwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.extract.arn}:*"]
  }

  # Put (conditional write) + Get (HeadObject for the idempotency checksum).
  # No DeleteObject: the function cannot remove raw data, even if compromised.
  statement {
    sid       = "WriteRawPages"
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["${aws_s3_bucket.this["raw"].arn}/route=*"]
  }

  statement {
    sid       = "ReadEiaKey"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.eia_api_key.arn]
  }

  # The tenant key, and only when S3 or Secrets Manager use it on the
  # function's behalf: the role cannot call KMS directly to decrypt arbitrary data.
  statement {
    sid       = "UseTenantKeyViaServices"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
    resources = [aws_kms_key.tenant.arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values = [
        "s3.${local.region}.amazonaws.com",
        "secretsmanager.${local.region}.amazonaws.com",
      ]
    }
  }
}

resource "aws_iam_role_policy" "extract" {
  name   = "extract"
  role   = aws_iam_role.extract.id
  policy = data.aws_iam_policy_document.extract.json
}

# ------------------------------------------------------------------ function
resource "aws_lambda_function" "extract" {
  #checkov:skip=CKV_AWS_117:No VPC: the function only calls the public EIA API and AWS endpoints. A VPC would need a NAT gateway (~US$32/month), over the US$5 budget, with no security gain for public data.
  #checkov:skip=CKV_AWS_116:Invoked synchronously by Step Functions, which owns retries and routes failures to the pipeline DLQ; a function-level DLQ only applies to async invokes.
  #checkov:skip=CKV_AWS_115:No reserved concurrency: new accounts have a low concurrency quota and reserving it can fail the apply. Concurrency is bounded by the state machine's Map (max 3).
  #checkov:skip=CKV_AWS_173:Environment variables hold no secrets (bucket name, secret ARN); the API key is read from Secrets Manager at runtime.
  #checkov:skip=CKV_AWS_272:Code signing is out of scope for this challenge; the package is built from the reviewed repo by CI.
  #checkov:skip=CKV_AWS_50:X-Ray off to keep the budget and the IAM surface small; runs are traced by run_id in structured logs and Step Functions history.
  function_name    = local.extract_name
  description      = "Downloads one EIA nuclear-outage route into the raw zone"
  role             = aws_iam_role.extract.arn
  runtime          = "python3.13"
  architectures    = ["arm64"] # Graviton: ~20% cheaper per GB-s
  handler          = "outage_pipeline.extract.handler"
  filename         = data.archive_file.src.output_path
  source_code_hash = data.archive_file.src.output_base64sha256 # redeploy only when code changes
  layers           = [data.aws_ssm_parameter.powertools_layer.value]
  memory_size      = 512
  # Each page: up to 3 attempts of ~70 s (the CDN times out at ~60 s) plus backoff.
  timeout = 300

  environment {
    variables = {
      RAW_BUCKET              = aws_s3_bucket.this["raw"].bucket
      EIA_SECRET_ARN          = aws_secretsmanager_secret.eia_api_key.arn
      LOOKBACK_DAYS           = tostring(var.lookback_days)
      DEPLOYMENT              = local.name # EMF metric dimension
      POWERTOOLS_SERVICE_NAME = "outage-extract"
      POWERTOOLS_LOG_LEVEL    = "INFO"
    }
  }

  logging_config {
    log_format = "Text" # Powertools already emits one JSON object per line
    log_group  = aws_cloudwatch_log_group.extract.name
  }

  depends_on = [aws_iam_role_policy.extract]
}
