variable "tenant" {
  description = "Tenant identifier. Lowercase letters/digits, no hyphens, so resource names stay parseable (op-<tenant>-<environment>-<resource>)."
  type        = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,11}$", var.tenant))
    error_message = "tenant must be 2-12 chars, lowercase letters and digits, starting with a letter."
  }
}

variable "environment" {
  description = "Deployment environment."
  type        = string
  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be one of: dev, staging, prod."
  }
}

variable "alert_emails" {
  description = "Recipients of budget (and later operational) alerts. Supplied from outside the repo (.env / CI variable)."
  type        = list(string)
  validation {
    condition     = length(var.alert_emails) > 0 && alltrue([for e in var.alert_emails : can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", e))])
    error_message = "alert_emails must contain at least one valid email address."
  }
  sensitive = true # kept out of plan output and CI logs
}

variable "monthly_budget_usd" {
  description = "Monthly cost budget for this deployment, in USD."
  type        = number
  default     = 5
}

variable "force_destroy" {
  description = "Let destroy delete non-empty buckets. true here so destroy leaves nothing billing behind; false for a real production tenant."
  type        = bool
  default     = true
}

variable "athena_results_retention_days" {
  description = "Days to keep Athena query results (they may contain query output, so keep it short)."
  type        = number
  default     = 7
}

variable "audit_log_retention_days" {
  description = "Days to keep data-event audit logs."
  type        = number
  default     = 90
}

variable "lookback_days" {
  description = "Trailing window re-read on each scheduled run. EIA publishes with a 1-2 day lag and may revise recent days; the MERGE makes re-reads idempotent."
  type        = number
  default     = 7
}

variable "lambda_log_retention_days" {
  description = "Retention of the pipeline Lambda log groups."
  type        = number
  default     = 30
}

variable "powertools_version" {
  description = "Pinned Powertools for AWS Lambda (Python) version, resolved to the regional layer ARN."
  type        = string
  default     = "3.41.0"
}

variable "athena_bytes_scanned_cutoff" {
  description = "Per-query bytes-scanned limit enforced by every workgroup (cost guardrail). 1 GiB ~ US$0.005 per query; the whole dataset is far smaller."
  type        = number
  default     = 1073741824
}

variable "max_quarantine_ratio" {
  description = "Share of invalid rows in a route above which the transform fails without touching curated data."
  type        = number
  default     = 0.05
}

variable "schedule_expression" {
  description = "When the daily refresh runs (EventBridge Scheduler expression, UTC)."
  type        = string
  default     = "cron(0 6 * * ? *)"
}

variable "schedule_enabled" {
  description = "Turn the daily schedule on/off without destroying it (e.g. pause a tenant)."
  type        = bool
  default     = true
}
