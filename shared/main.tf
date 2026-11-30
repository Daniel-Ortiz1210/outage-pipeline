# Shared (account-level) layer: things that exist once per AWS account no
# matter how many tenants it hosts. In a one-account-per-tenant (BYOC) model,
# this layer is applied in every tenant account.
#   - Account-wide S3 Block Public Access (no bucket can ever become public)
#   - Management-event CloudTrail (who changed what, in every region)
#   - Cost allocation tag activation (needed by the per-tenant budgets)

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  backend "s3" {
    key          = "shared/terraform.tfstate"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      project     = "outage-pipeline"
      tenant      = "platform"
      environment = "shared"
      owner       = var.owner
      managed-by  = "terraform"
      layer       = "shared"
    }
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id  = data.aws_caller_identity.current.account_id
  trail_name  = "op-account-management"
  trail_arn   = "arn:${data.aws_partition.current.partition}:cloudtrail:${var.region}:${local.account_id}:trail/${local.trail_name}"
  logs_bucket = "op-account-cloudtrail-${local.account_id}-${var.region}"
}

# ------------------------------------------------- account-wide public block

resource "aws_s3_account_public_access_block" "this" {
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ------------------------------------------------- management-event trail

resource "aws_s3_bucket" "trail" {
  #checkov:skip=CKV_AWS_145:SSE-S3 for account management logs, consistent with the trail itself (see CKV_AWS_35 below); private, TLS-only, versioned, account-wide Block Public Access.
  #checkov:skip=CKV_AWS_18:This bucket only receives CloudTrail deliveries; logging access to the log bucket would need yet another bucket.
  #checkov:skip=CKV_AWS_144:Cross-region replication of a test account's audit logs is out of the US$5 budget; production would ship them to a separate log-archive account instead.
  #checkov:skip=CKV2_AWS_62:No consumer for S3 events on log deliveries.
  bucket = local.logs_bucket
  # Audit logs would normally be retained (force_destroy=false + Object Lock).
  # The challenge requires a destroy that leaves nothing billing behind, so the
  # trade-off is explicit and configurable.
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_public_access_block" "trail" {
  bucket                  = aws_s3_bucket.trail.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "trail" {
  bucket = aws_s3_bucket.trail.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "trail" {
  bucket = aws_s3_bucket.trail.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256" # account-level logs; tenant data uses per-tenant CMKs
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id
  rule {
    id     = "expire-logs"
    status = "Enabled"
    filter {}
    expiration {
      days = var.log_retention_days
    }
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_iam_policy_document" "trail_bucket" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.trail.arn, "${aws_s3_bucket.trail.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # CloudTrail checks the bucket ACL before delivering. SourceArn pins the
  # permission to this one trail (confused-deputy protection).
  statement {
    sid       = "CloudTrailAclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.trail.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid       = "CloudTrailWrite"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.trail.arn}/AWSLogs/${local.account_id}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }
}

resource "aws_s3_bucket_policy" "trail" {
  bucket     = aws_s3_bucket.trail.id
  policy     = data.aws_iam_policy_document.trail_bucket.json
  depends_on = [aws_s3_bucket_public_access_block.trail]
}

resource "aws_cloudtrail" "management" {
  #checkov:skip=CKV_AWS_35:Account management logs use SSE-S3 in a private, TLS-only, versioned bucket behind account-wide Block Public Access. Tenant data (and the tenant data-event trails) use per-tenant CMKs; a CMK here adds cost and a key-policy dependency without isolating anything.
  #checkov:skip=CKV_AWS_252:SNS notifications per log-file delivery are not consumed; alerting is built on CloudWatch alarms.
  #checkov:skip=CKV2_AWS_10:Delivering the trail to CloudWatch Logs adds ingestion cost with no metric filter or alarm consuming it; logs are queried from S3 when needed.
  name                          = local.trail_name
  s3_bucket_name                = aws_s3_bucket.trail.id
  is_multi_region_trail         = true # API calls in any region are audited
  include_global_service_events = true # IAM, STS, CloudFront live in us-east-1
  enable_log_file_validation    = true # tamper evidence via signed digest files

  # The first copy of management events per account is free; data events are
  # recorded per tenant in the tenant module, scoped to tenant buckets.
  depends_on = [aws_s3_bucket_policy.trail]
}

# ------------------------------------------------- cost allocation tags

# Budgets filter on the 'tenant' tag, which only works once the tag is
# activated for cost allocation. AWS rejects activation until the tag key has
# appeared in billing data (up to 24 h after first tagging), so this is opt-in:
# flip activate_cost_allocation_tags to true on the day after the first deploy.
resource "aws_ce_cost_allocation_tag" "this" {
  for_each = var.activate_cost_allocation_tags ? toset(["tenant", "environment", "owner"]) : toset([])
  tag_key  = each.value
  status   = "Active"
}
