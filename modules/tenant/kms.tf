# One customer-managed key per tenant. Encrypts the tenant's buckets, secret
# and audit logs. Deleting or disabling it cuts access to that tenant only,
# and its key policy is a second, independent wall between tenants.

data "aws_iam_policy_document" "kms" {
  #checkov:skip=CKV_AWS_109:Key policy, not an identity policy: resources "*" means "this key only". The root statement is the AWS-documented default that keeps the key manageable.
  #checkov:skip=CKV_AWS_111:Same as above: write actions are scoped to this single key by being in its key policy; service statements are pinned with aws:SourceArn.
  #checkov:skip=CKV_AWS_356:In a key policy the only valid resource is "*" (the key itself); it cannot be narrowed further.

  # Standard root statement: delegates key access to IAM policies in this
  # account. Without it the key could become unmanageable (no one can edit the
  # policy). The kms:* wildcard is intentional and scoped to this key only.
  statement {
    sid       = "AccountAdministration"
    actions   = ["kms:*"]
    resources = ["*"] # in a key policy "*" means "this key"
    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${local.account_id}:root"]
    }
  }

  # CloudTrail encrypts this tenant's data-event logs with this key. The
  # SourceArn condition limits it to this tenant's trail.
  statement {
    sid       = "CloudTrailEncryptLogs"
    actions   = ["kms:GenerateDataKey*"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.data_trail_arn]
    }
    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:aws:cloudtrail:arn"
      values   = ["arn:${local.partition}:cloudtrail:*:${local.account_id}:trail/*"]
    }
  }

  statement {
    sid       = "CloudTrailDescribeKey"
    actions   = ["kms:DescribeKey"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.data_trail_arn]
    }
  }

  # CloudWatch Logs encrypts this tenant's Lambda and Step Functions log groups. The encryption
  # context names the log group, so the key can't be used for any other one.
  statement {
    sid = "CloudWatchLogsEncrypt"
    actions = [
      "kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*",
    ]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["logs.${local.region}.amazonaws.com"]
    }
    condition {
      test     = "ArnLike"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values = [
        "arn:${local.partition}:logs:${local.region}:${local.account_id}:log-group:/aws/lambda/${local.name}-*",
        "arn:${local.partition}:logs:${local.region}:${local.account_id}:log-group:/aws/vendedlogs/states/${local.name}-*",
      ]
    }
  }

  # CloudWatch alarms and the failed-run EventBridge rule publish to the
  # tenant's encrypted SNS topic, so they need to use this key for it.
  statement {
    sid       = "AlertsPublishToEncryptedTopic"
    actions   = ["kms:GenerateDataKey*", "kms:Decrypt"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com", "events.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_kms_key" "tenant" {
  description             = "${local.name} data encryption key"
  enable_key_rotation     = true # yearly automatic rotation of key material
  deletion_window_in_days = 7    # minimum: short so destroy/redeploy is fast
  policy                  = data.aws_iam_policy_document.kms.json
}

resource "aws_kms_alias" "tenant" {
  name          = "alias/${local.name}"
  target_key_id = aws_kms_key.tenant.key_id
}
