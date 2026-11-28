# Deployment: globex-prod — promoted after manual approval.
# To move this tenant into its own AWS account (BYOC), add:
#   assume_role_arn = "arn:aws:iam::<tenant-account-id>:role/op-deployer"
tenant             = "globex"
environment        = "prod"
owner              = "platform-team"
monthly_budget_usd = 5
