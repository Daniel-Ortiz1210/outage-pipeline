# One tenant deployment of Outage Pipeline. Everything a tenant owns is
# created here; instances differ only in their input variables.
#
# Naming convention: op-<tenant>-<environment>-<resource>
#   (+ account id on S3 buckets, whose names are global)
# Tagging: tenant/environment/owner/project/managed-by come from the calling
#   provider's default_tags, so no resource can be created untagged.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

locals {
  name       = "op-${var.tenant}-${var.environment}"
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region
  partition  = data.aws_partition.current.partition

  # Per-bucket settings. expire_days = null means objects are kept.
  buckets = {
    raw            = { expire_days = null } # landing zone: immutable, every run kept
    curated        = { expire_days = null } # analytical tables (Iceberg)
    athena-results = { expire_days = var.athena_results_retention_days }
    audit          = { expire_days = var.audit_log_retention_days } # data-event trail
  }

  data_trail_name = "${local.name}-data-events"
  data_trail_arn  = "arn:${local.partition}:cloudtrail:${local.region}:${local.account_id}:trail/${local.data_trail_name}"
}
