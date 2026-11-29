variable "region" {
  description = "AWS region of the deployment."
  type        = string
  default     = "us-east-1"
}

variable "tenant" {
  description = "Tenant identifier (see modules/tenant)."
  type        = string
}

variable "environment" {
  description = "dev | staging | prod."
  type        = string
}

variable "owner" {
  description = "Value of the 'owner' tag."
  type        = string
}

variable "alert_emails" {
  description = "Alert recipients. Not stored in the repo: set TF_VAR_alert_emails (Makefile reads ALERT_EMAIL from .env; CI from a repository variable)."
  type        = list(string)
  sensitive   = true # kept out of plan output and CI logs
}

variable "monthly_budget_usd" {
  description = "Monthly budget for this deployment, USD."
  type        = number
  default     = 5
}

variable "force_destroy" {
  description = "Allow destroy to empty and delete buckets."
  type        = bool
  default     = true
}

variable "assume_role_arn" {
  description = "Optional role in the tenant's own AWS account to deploy into (BYOC). null = current account."
  type        = string
  default     = null
}
