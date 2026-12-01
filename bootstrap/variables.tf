variable "region" {
  description = "AWS region for the state bucket and all platform resources."
  type        = string
  default     = "us-east-1"
}

variable "owner" {
  description = "Value of the 'owner' tag (team or person accountable)."
  type        = string
  default     = "platform-team"
}

variable "github_oidc_sub_prefix" {
  description = <<-EOT
    Subject prefix of this repository's GitHub OIDC tokens. GitHub uses immutable ids
    (owner@<owner_id>/<repo>@<repo_id>), so a deleted-and-recreated repo with the same name
    cannot assume the CI roles. Get it with:
      gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq .sub_claim_prefix
  EOT
  type        = string
  default     = "repo:Daniel-Ortiz1210@84885581/outage-pipeline@1478256199"
  validation {
    condition     = can(regex("^repo:[^/:]+/[^/:]+$", var.github_oidc_sub_prefix))
    error_message = "Expected repo:<owner>[@id]/<repo>[@id] (no trailing ':')."
  }
}
