variable "region" {
  description = "Home region of the account trail and its bucket."
  type        = string
  default     = "us-east-1"
}

variable "owner" {
  description = "Value of the 'owner' tag."
  type        = string
  default     = "platform-team"
}

variable "log_retention_days" {
  description = "Days to keep CloudTrail management logs."
  type        = number
  default     = 90
}

variable "force_destroy" {
  description = "Allow destroy to delete the trail bucket with its logs (true for this challenge; false in production)."
  type        = bool
  default     = true
}

variable "activate_cost_allocation_tags" {
  description = "Activate tenant/environment/owner as cost allocation tags. Only possible once the keys appear in billing data (~24 h after first deploy)."
  type        = bool
  default     = false
}
