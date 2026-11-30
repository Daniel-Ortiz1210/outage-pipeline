# Outage Pipeline — operator/engineer entry points.
#   make bootstrap                    one-time account bootstrap
#   make shared-plan | shared-apply   account-level layer
#   make plan  TENANT=acme-dev        any tenant: driven by deploy/tenants/<TENANT>.tfvars
#   make apply TENANT=acme-dev
#   make put-secret TENANT=acme-dev   load EIA key from .env into Secrets Manager
#   make destroy TENANT=acme-dev
#   make invoke-extract TENANT=acme-dev ROUTE=us [START=2024-01-01 END=2024-01-31]
#   make trigger TENANT=acme-dev [START=... END=...]  run the pipeline (Operator)
#   make run TENANT=acme-dev [START=... END=...]  stages by hand, no state machine
SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c

# Local settings (AWS_PROFILE, AWS_REGION, ALERT_EMAIL). Only these are
# exported: EIA_API_KEY in .env is deliberately NOT passed to Terraform.
-include .env
REGION      := $(or $(AWS_REGION),us-east-1)
AWS_REGION  := $(REGION)
export AWS_REGION
export TF_VAR_alert_emails = ["$(ALERT_EMAIL)"]

# Locally a named profile (from .env); in CI there is none: OIDC credentials
# arrive as environment variables. An empty AWS_PROFILE must not be exported,
# the CLI would look for a profile named "".
ifneq ($(strip $(AWS_PROFILE)),)
export AWS_PROFILE
PROFILE_ENV := AWS_PROFILE=$(AWS_PROFILE)
endif

# $(shell) does not inherit exported variables in GNU make 3.81 (the macOS
# default), so the profile is passed explicitly. An empty account id would
# silently target a bucket named "op-tfstate--<region>", hence the guard.
ACCOUNT      = $(shell $(PROFILE_ENV) aws sts get-caller-identity --query Account --output text 2>/dev/null)
STATE_BUCKET = op-tfstate-$(or $(ACCOUNT),$(error Could not resolve the AWS account id: no valid AWS credentials (locally: aws login --profile <profile>)))-$(REGION)
TFVARS       = tenants/$(TENANT).tfvars
# Separate .terraform dir per tenant: switching TENANT can never reuse another
# tenant's initialised backend and apply against the wrong state.
TF_TENANT    = cd deploy && TF_DATA_DIR=.terraform/$(TENANT) terraform

.PHONY: help bootstrap bootstrap-destroy shared-init shared-plan shared-apply shared-destroy \
        check-tenant init plan apply destroy ci-plan ci-apply put-secret invoke-extract invoke-transform run trigger fmt validate lint test

help:
	@sed -n '2,11p' Makefile

bootstrap:
	./bootstrap/bootstrap.sh

bootstrap-destroy: # last step of a full teardown
	./bootstrap/destroy.sh

# ---------------------------------------------------------------- shared
shared-init:
	cd shared && terraform init -input=false -reconfigure \
	  -backend-config="bucket=$(STATE_BUCKET)" -backend-config="region=$(REGION)"
shared-plan: shared-init
	cd shared && terraform plan -input=false
shared-apply: shared-init
	cd shared && terraform apply -input=false
shared-destroy: shared-init
	cd shared && terraform destroy -input=false

# ---------------------------------------------------------------- tenants
check-tenant:
	@[[ -n "$(TENANT)" ]] || { echo "usage: make <target> TENANT=<deployment>  (one of: $$(ls deploy/tenants | sed 's/.tfvars//' | xargs))"; exit 1; }
	@[[ -f deploy/$(TFVARS) ]] || { echo "unknown tenant '$(TENANT)': deploy/$(TFVARS) not found"; exit 1; }
	@[[ -n "$(ALERT_EMAIL)" ]] || { echo "ALERT_EMAIL is not set (add it to .env)"; exit 1; }

init: check-tenant
	$(TF_TENANT) init -input=false -reconfigure \
	  -backend-config="bucket=$(STATE_BUCKET)" \
	  -backend-config="key=tenants/$(TENANT)/terraform.tfstate" \
	  -backend-config="region=$(REGION)"

plan: init
	$(TF_TENANT) plan -input=false -var-file=$(TFVARS)

apply: init
	$(TF_TENANT) apply -input=false -var-file=$(TFVARS)

destroy: init
	$(TF_TENANT) destroy -input=false -var-file=$(TFVARS)

# CI (GitHub Actions): non-interactive. ci-plan saves the plan text for the PR
# comment; ci-apply applies exactly the plan it just computed.
ci-plan: init
	@mkdir -p build
	$(TF_TENANT) plan -input=false -no-color -lock-timeout=120s -var-file=$(TFVARS) \
	  -out=tfplan-$(TENANT) | tee ../build/plan-$(TENANT).txt

ci-apply: init
	$(TF_TENANT) plan -input=false -lock-timeout=120s -var-file=$(TFVARS) -out=tfplan-$(TENANT)
	$(TF_TENANT) apply -input=false -lock-timeout=120s tfplan-$(TENANT)

# Reads EIA_API_KEY from .env and pipes it via stdin: it never appears in the
# process list, shell history, Terraform state or CI logs.
put-secret: check-tenant
	@key="$$(grep -E '^EIA_API_KEY=' .env | cut -d= -f2- | tr -d '\r[:space:]')"; \
	  [[ -n "$$key" ]] || { echo "EIA_API_KEY missing in .env"; exit 1; }; \
	  printf '%s' "$$key" | aws secretsmanager put-secret-value \
	    --secret-id "op-$(TENANT)/eia-api-key" --secret-string file:///dev/stdin \
	    --query '{secret:Name,version:VersionId}' --output table

# Manual run of the extract stage for one route (the Operator path until the
# state machine exists). Result printed here; logs go to CloudWatch.
ROUTE ?= us
invoke-extract: check-tenant
	@mkdir -p build; payload="$$(jq -cn --arg r "$(ROUTE)" --arg s "$(START)" --arg e "$(END)" \
	    --arg id "$(or $(RUN_ID),manual-$$(date -u +%Y%m%dT%H%M%SZ))" \
	    '{run_id:$$id, route:$$r} + (if $$s != "" then {start:$$s} else {} end) + (if $$e != "" then {end:$$e} else {} end)')"; \
	  echo "invoking op-$(TENANT)-extract with $$payload"; \
	  aws lambda invoke --function-name "op-$(TENANT)-extract" \
	    --cli-binary-format raw-in-base64-out --cli-read-timeout 310 \
	    --payload "$$payload" build/invoke-result.json >/dev/null; \
	  jq . build/invoke-result.json

ROUTES ?= us facility generator
invoke-transform: check-tenant
	@[[ -n "$(RUN_ID)" ]] || { echo "usage: make invoke-transform TENANT=... RUN_ID=..."; exit 1; }
	@mkdir -p build; payload="$$(jq -cn --arg id "$(RUN_ID)" --arg r "$(ROUTES)" \
	    '{run_id:$$id, routes:($$r | split(" "))}')"; \
	  echo "invoking op-$(TENANT)-transform with $$payload"; \
	  aws lambda invoke --function-name "op-$(TENANT)-transform" \
	    --cli-binary-format raw-in-base64-out --cli-read-timeout 610 \
	    --payload "$$payload" build/invoke-result.json >/dev/null; \
	  jq . build/invoke-result.json

# Operator trigger: start the state machine (same path as the daily schedule).
trigger: check-tenant
	./scripts/trigger_run.sh $(TENANT) $(if $(START),--start $(START)) $(if $(END),--end $(END)) --wait

# Whole pipeline by hand, bypassing the state machine (debugging a stage): extract every route under one run_id, then transform.
run: check-tenant
	@id="$(or $(RUN_ID),manual-$$(date -u +%Y%m%dT%H%M%SZ))"; \
	  for r in $(ROUTES); do $(MAKE) -s invoke-extract ROUTE=$$r RUN_ID=$$id; done; \
	  $(MAKE) -s invoke-transform RUN_ID=$$id

# ---------------------------------------------------------------- quality
fmt:
	terraform fmt -recursive
validate:
	@for d in bootstrap shared deploy; do \
	  (cd $$d && TF_DATA_DIR=.terraform/validate terraform init -backend=false -input=false >/dev/null && \
	   TF_DATA_DIR=.terraform/validate terraform validate -no-color) || exit 1; done
lint:
	tflint --recursive
	uvx checkov==3.4.10 -d . --framework terraform --quiet --compact # same build as CI (the Homebrew one loads fewer checks)
test:
	uv run pytest -q
