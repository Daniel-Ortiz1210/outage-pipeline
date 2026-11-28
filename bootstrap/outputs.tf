output "state_bucket" {
  description = "Remote state bucket used by every other layer."
  value       = aws_s3_bucket.state.bucket
}

output "github_oidc_provider_arn" {
  description = "OIDC provider that CI roles trust."
  value       = aws_iam_openid_connect_provider.github.arn
}
