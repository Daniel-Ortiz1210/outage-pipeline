# Single deployment root for every tenant. A tenant is selected entirely by
# configuration: tenants/<deployment>.tfvars + a state key derived from the
# deployment name (see Makefile). No code is copied per tenant.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  # Partial config: bucket, key and region come from `make init TENANT=...`,
  # one state file per deployment (tenants/<deployment>/terraform.tfstate).
  backend "s3" {
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region

  # BYOC-ready: set assume_role_arn in a tenant's tfvars to deploy into that
  # tenant's own AWS account from a central identity. Unset = current account.
  dynamic "assume_role" {
    for_each = var.assume_role_arn == null ? [] : [var.assume_role_arn]
    content {
      role_arn     = assume_role.value
      session_name = "op-deploy-${var.tenant}-${var.environment}"
    }
  }

  default_tags {
    tags = {
      project     = "outage-pipeline"
      tenant      = var.tenant
      environment = var.environment
      owner       = var.owner
      managed-by  = "terraform"
    }
  }
}

module "tenant" {
  source = "../modules/tenant"

  tenant             = var.tenant
  environment        = var.environment
  alert_emails       = var.alert_emails
  monthly_budget_usd = var.monthly_budget_usd
  force_destroy      = var.force_destroy
}
