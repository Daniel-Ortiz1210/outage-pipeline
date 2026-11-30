# Data-event trail for this tenant: records every object-level read and write
# on the raw and curated buckets (who read which file, from which role).
# This is the audit evidence behind US-04/US-07 — e.g. it shows a denied
# GetObject by the Viewer role on facility data.
#
# Management events are NOT recorded here (the account trail in shared/ does
# that once for free); a second copy would be billed.

resource "aws_cloudtrail" "data_events" {
  #checkov:skip=CKV_AWS_67:Data events for this tenant's buckets are regional; the buckets exist only in this region. Multi-region management events are covered by the account trail (shared/).
  #checkov:skip=CKV_AWS_252:SNS notifications per log-file delivery are not consumed by anyone; operational alerting is built on CloudWatch alarms instead.
  #checkov:skip=CKV2_AWS_10:Delivering data events to CloudWatch Logs adds ingestion cost with no metric filter or alarm consuming it; the audit record is in the tenant's encrypted audit bucket.
  name                          = local.data_trail_name
  s3_bucket_name                = aws_s3_bucket.this["audit"].id
  kms_key_id                    = aws_kms_key.tenant.arn
  is_multi_region_trail         = false
  include_global_service_events = false
  enable_log_file_validation    = true

  advanced_event_selector {
    name = "Object access on tenant data buckets"
    field_selector {
      field  = "eventCategory"
      equals = ["Data"]
    }
    field_selector {
      field  = "resources.type"
      equals = ["AWS::S3::Object"]
    }
    field_selector {
      field = "resources.ARN"
      starts_with = [
        "${aws_s3_bucket.this["raw"].arn}/",
        "${aws_s3_bucket.this["curated"].arn}/",
      ]
    }
  }

  depends_on = [aws_s3_bucket_policy.this, aws_kms_key.tenant]
}
