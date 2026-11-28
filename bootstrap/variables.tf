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
