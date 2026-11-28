# Monthly budget per deployment (US-08). Scoped with the cost allocation tag
# tenant=<tenant>, so each tenant's spend is tracked separately. Caveat: tag
# filtering only works once 'tenant' is activated as a cost allocation tag
# (shared/ layer, ~24 h after first deploy); until then the budget reports $0.

resource "aws_budgets_budget" "monthly" {
  name         = "${local.name}-monthly"
  budget_type  = "COST"
  time_unit    = "MONTHLY"
  limit_amount = format("%.1f", var.monthly_budget_usd) # AWS stores "5.0"; "5" would drift on every plan
  limit_unit   = "USD"

  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:tenant$%s", var.tenant)]
  }

  # Early warning on actual spend...
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = var.alert_emails
  }

  # ...and "before it exceeds" (US-08): alert when the month's forecast passes 100%.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = var.alert_emails
  }
}
