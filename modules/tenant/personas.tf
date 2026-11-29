# Human personas, one role each per tenant (US03, US04, US07):
#   analyst  - SQL over all four curated tables
#   viewer   - SQL over national_outages and fleet_offline_share ONLY
#   operator - runs the pipeline, reads alarms and the DLQ; never reads data
#
# Assumed by principals of this account with short-lived STS sessions (README:
# "Assuming a persona"). Allows are minimal and name only this tenant's ARNs,
# so other tenants are implicitly denied; explicit Denies are a second wall
# that a later, broader Allow cannot override.
# Proven against the deployed account by scripts/prove_denials.sh.

locals {
  glue_prefix   = "arn:${local.partition}:glue:${local.region}:${local.account_id}"
  glue_table    = { for t in keys(local.curated_tables) : t => "${local.glue_prefix}:table/${local.glue_database}/${t}" }
  athena_prefix = "arn:${local.partition}:athena:${local.region}:${local.account_id}"
  results_prefix = {
    for wg in local.athena_workgroups : wg => "${local.results_arn}/${wg}/"
  }

  # What each query persona may read. The viewer's list is the whole Viewer rule.
  query_personas = {
    analyst = { tables = keys(local.curated_tables) }
    viewer  = { tables = ["national_outages", "fleet_offline_share"] }
  }
  # Everything in curated the viewer must never reach, by any path.
  viewer_forbidden_tables = ["facility_outages", "generator_outages"]
}

data "aws_iam_policy_document" "persona_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${local.account_id}:root"] # delegates to IAM: only identities allowed to assume it can
    }
  }
}

resource "aws_iam_role" "persona" {
  for_each             = toset(["analyst", "viewer", "operator"])
  name                 = "${local.name}-${each.key}"
  description          = "Outage Pipeline ${each.key} persona for ${var.tenant} (${var.environment})"
  assume_role_policy   = data.aws_iam_policy_document.persona_assume.json
  max_session_duration = 3600
}

# ------------------------------------------------------- query personas
data "aws_iam_policy_document" "query_persona" {
  #checkov:skip=CKV_AWS_356:athena:ListWorkGroups/ListEngineVersions only accept Resource "*"; they list names, no data.
  for_each = local.query_personas

  statement {
    sid = "QueryInOwnWorkgroup"
    actions = [
      "athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults",
      "athena:StopQueryExecution", "athena:GetWorkGroup", "athena:ListQueryExecutions",
      "athena:BatchGetQueryExecution",
    ]
    resources = [aws_athena_workgroup.this[each.key].arn]
  }
  statement {
    sid       = "BrowseCatalog"
    actions   = ["athena:GetDataCatalog", "athena:ListDatabases", "athena:GetDatabase", "athena:ListTableMetadata", "athena:GetTableMetadata"]
    resources = ["${local.athena_prefix}:datacatalog/AwsDataCatalog"]
  }
  statement {
    sid       = "ListWorkgroups"
    actions   = ["athena:ListWorkGroups", "athena:ListEngineVersions"]
    resources = ["*"]
  }

  # Glue: this tenant's database and only the allowed tables.
  statement {
    sid     = "ReadAllowedTables"
    actions = ["glue:GetDatabase", "glue:GetTable", "glue:GetPartitions", "glue:GetPartition", "glue:BatchGetPartition"]
    resources = concat(
      [local.glue_arns.catalog, local.glue_arns.database],
      [for t in each.value.tables : local.glue_table[t]],
    )
  }

  # S3: Iceberg files of the allowed tables (Athena reads them as the caller).
  statement {
    sid       = "ReadAllowedTableFiles"
    actions   = ["s3:GetObject"]
    resources = [for t in each.value.tables : "${local.curated_arn}/iceberg/${t}/*"]
  }
  statement {
    sid       = "ListAllowedTableFiles"
    actions   = ["s3:ListBucket"]
    resources = [local.curated_arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = [for t in each.value.tables : "iceberg/${t}/*"]
    }
  }

  # Own query results only (another persona's results can contain its data).
  statement {
    sid       = "OwnQueryResults"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload"]
    resources = ["${local.results_prefix[each.key]}*"]
  }
  statement {
    sid       = "ListOwnQueryResults"
    actions   = ["s3:ListBucket"]
    resources = [local.results_arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${each.key}/*"]
    }
  }
  statement {
    sid       = "BucketLocation"
    actions   = ["s3:GetBucketLocation"]
    resources = [local.curated_arn, local.results_arn]
  }

  statement {
    sid       = "TenantKeyViaS3"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_key.tenant.arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${local.region}.amazonaws.com"]
    }
  }

  # Both query personas: never raw, staging or quarantine, never another
  # workgroup or the pipeline itself.
  statement {
    sid     = "DenyNonCuratedData"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      local.raw_arn, "${local.raw_arn}/*",
      "${local.curated_arn}/staging/*", "${local.curated_arn}/quarantine/*",
    ]
  }
  statement {
    sid       = "DenyOtherWorkgroups"
    effect    = "Deny"
    actions   = ["athena:*"]
    resources = [for wg, w in aws_athena_workgroup.this : w.arn if wg != each.key]
  }
  statement {
    sid       = "DenyOtherQueryResults"
    effect    = "Deny"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = [for wg, p in local.results_prefix : "${p}*" if wg != each.key]
  }
  statement {
    sid       = "DenyStagingTables"
    effect    = "Deny"
    actions   = ["glue:*"]
    resources = ["${local.glue_prefix}:table/${local.glue_database}/staging_*"]
  }

  # Viewer only: the national-only rule, enforced on every path.
  dynamic "statement" {
    for_each = each.key == "viewer" ? [1] : []
    content {
      sid       = "ViewerDenyDetailTables"
      effect    = "Deny"
      actions   = ["glue:*"]
      resources = [for t in local.viewer_forbidden_tables : local.glue_table[t]]
    }
  }
  dynamic "statement" {
    for_each = each.key == "viewer" ? [1] : []
    content {
      sid       = "ViewerDenyDetailFiles"
      effect    = "Deny"
      actions   = ["s3:*"]
      resources = [for t in local.viewer_forbidden_tables : "${local.curated_arn}/iceberg/${t}/*"]
    }
  }
  dynamic "statement" {
    for_each = each.key == "viewer" ? [1] : []
    content {
      sid       = "ViewerDenyOperationalData"
      effect    = "Deny"
      actions   = ["logs:*", "states:*", "sqs:*", "lambda:*"]
      resources = ["*"] # Deny: nothing operational, even if granted elsewhere
    }
  }
}

resource "aws_iam_role_policy" "query_persona" {
  for_each = local.query_personas
  name     = "${each.key}-access"
  role     = aws_iam_role.persona[each.key].id
  policy   = data.aws_iam_policy_document.query_persona[each.key].json
}

# --------------------------------------------------------------- operator
data "aws_iam_policy_document" "operator" {
  #checkov:skip=CKV_AWS_356:cloudwatch:DescribeAlarms/GetMetricData/ListMetrics only accept Resource "*"; they expose metrics, not data.
  #checkov:skip=CKV_AWS_111:No write action here uses "*"; the Deny statements use "*" on purpose.
  statement {
    sid       = "RunAndRedrivePipeline"
    actions   = ["states:StartExecution", "states:DescribeStateMachine", "states:ListExecutions"]
    resources = [aws_sfn_state_machine.pipeline.arn]
  }
  statement {
    sid = "InspectRuns"
    actions = [
      "states:DescribeExecution", "states:GetExecutionHistory",
      "states:RedriveExecution", "states:StopExecution",
    ]
    resources = ["arn:${local.partition}:states:${local.region}:${local.account_id}:execution:${local.pipeline_name}:*"]
  }
  statement {
    sid       = "AlarmsAndMetrics"
    actions   = ["cloudwatch:DescribeAlarms", "cloudwatch:GetMetricData", "cloudwatch:ListMetrics", "cloudwatch:DescribeAlarmHistory"]
    resources = ["*"]
  }
  statement {
    sid     = "ReadPipelineLogs" # counts and errors only; rows never go to logs
    actions = ["logs:FilterLogEvents", "logs:GetLogEvents", "logs:DescribeLogStreams", "logs:StartQuery", "logs:GetQueryResults"]
    resources = [
      "${aws_cloudwatch_log_group.extract.arn}:*", "${aws_cloudwatch_log_group.transform.arn}:*",
      "${aws_cloudwatch_log_group.pipeline.arn}:*",
    ]
  }
  statement {
    sid       = "WorkTheDeadLetterQueue"
    actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"]
    resources = [aws_sqs_queue.dlq.arn]
  }

  statement {
    sid     = "DenyAllData"
    effect  = "Deny"
    actions = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
    resources = [
      local.raw_arn, "${local.raw_arn}/*", local.curated_arn, "${local.curated_arn}/*",
      local.results_arn, "${local.results_arn}/*",
    ]
  }
  statement {
    sid       = "DenyDataKey"
    effect    = "Deny"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey*", "kms:ReEncrypt*"]
    resources = [aws_kms_key.tenant.arn]
  }
  statement {
    sid       = "DenyQueryEngineAndCatalog"
    effect    = "Deny"
    actions   = ["athena:*", "glue:*", "secretsmanager:GetSecretValue"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "operator" {
  name   = "operator-access"
  role   = aws_iam_role.persona["operator"].id
  policy = data.aws_iam_policy_document.operator.json
}
