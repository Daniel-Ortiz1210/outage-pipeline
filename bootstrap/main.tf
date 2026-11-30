# Bootstrap layer: the only resources that must exist before any other
# Terraform can run. Applied once per AWS account by bootstrap.sh.
#   - S3 bucket for remote state (locking via S3 conditional writes, no DynamoDB)
#   - GitHub OIDC identity provider (CI roles are added in the CI stage)

terraform {
  required_version = ">= 1.10" # S3-native state locking (use_lockfile)
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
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
      layer       = "bootstrap"
    }
  }
}

data "aws_caller_identity" "current" {}

locals {
  # Derivable from the account id, so CI and the Makefile can compute it
  # instead of reading a generated file.
  state_bucket = "op-tfstate-${data.aws_caller_identity.current.account_id}-${var.region}"
}

# ---------------------------------------------------------------- state bucket

resource "aws_s3_bucket" "state" {
  #checkov:skip=CKV_AWS_145:Deliberately SSE-S3: this bucket is the root dependency of every layer; a CMK problem (policy, disabled key) would make every state unreadable. Access is controlled by IAM and the TLS-only bucket policy.
  #checkov:skip=CKV_AWS_18:State reads/writes are API calls recorded by the account management trail; server access logs would need a second bucket for little gain.
  #checkov:skip=CKV_AWS_144:Versioned; state is small and re-creatable from versions; cross-region replication adds a second bucket and cost.
  #checkov:skip=CKV2_AWS_62:No consumer for S3 events on state files.
  bucket = local.state_bucket
  # force_destroy stays false: destroying the bootstrap while state files still
  # exist must fail loudly instead of silently deleting every tenant's state.
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    object_ownership = "BucketOwnerEnforced" # disables ACLs entirely
  }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled" # recover from a corrupted or bad state write
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      # SSE-S3: encrypted at rest at no cost. A CMK here would add a key-policy
      # dependency to the one bucket everything else depends on.
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_iam_policy_document" "state" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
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
}

resource "aws_s3_bucket_policy" "state" {
  bucket     = aws_s3_bucket.state.id
  policy     = data.aws_iam_policy_document.state.json
  depends_on = [aws_s3_bucket_public_access_block.state]
}

# ---------------------------------------------------------------- GitHub OIDC

# Lets GitHub Actions exchange its per-job OIDC token for short-lived AWS
# credentials, so no AWS keys are ever stored as CI secrets.
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}
