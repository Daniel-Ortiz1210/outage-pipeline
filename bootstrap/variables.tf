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

variable "github_repo" {
  description = "GitHub repository (owner/name) whose workflows may assume the CI roles."
  type        = string
  default     = "Daniel-Ortiz1210/outage-pipeline"
}
