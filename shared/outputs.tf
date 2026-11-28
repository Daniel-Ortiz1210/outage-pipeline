output "management_trail_arn" {
  description = "Account-wide management-event trail."
  value       = aws_cloudtrail.management.arn
}

output "trail_bucket" {
  description = "Bucket receiving management-event logs."
  value       = aws_s3_bucket.trail.bucket
}
