#!/usr/bin/env bash
# Verifies the Part 1 foundation against the live account, independent of
# Terraform's own view: encryption, public access, tags, trails, secret, budget.
# Usage: AWS_PROFILE=outage-admin scripts/verify_foundation.sh acme-dev globex-prod
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/aws_env.sh" # AWS_PROFILE/AWS_REGION from .env unless already set
export AWS_REGION="${AWS_REGION:-us-east-1}"
A="$(aws sts get-caller-identity --query Account --output text)"
FAIL=0
ok()  { printf '  PASS  %s\n' "$1"; }
bad() { printf '  FAIL  %s\n' "$1"; FAIL=1; }
chk() { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 (got '$2', want '$3')"; }

for dep in "$@"; do
  tenant="${dep%-*}"; env="${dep#*-}"; name="op-${dep}"
  echo "== ${dep}"
  key_arn="$(aws kms describe-key --key-id "alias/${name}" --query KeyMetadata.Arn --output text 2>/dev/null)"
  [[ -n "$key_arn" ]] && ok "CMK alias/${name} exists" || bad "CMK alias/${name} missing"
  chk "CMK rotation enabled" "$(aws kms get-key-rotation-status --key-id "$key_arn" --query KeyRotationEnabled --output text)" "True"

  for b in raw curated athena-results audit; do
    bucket="${name}-${b}-${A}"
    algo="$(aws s3api get-bucket-encryption --bucket "$bucket" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.[SSEAlgorithm,KMSMasterKeyID]' --output text 2>/dev/null)"
    chk "${b}: SSE-KMS with tenant CMK" "$algo" "aws:kms	${key_arn}"
    chk "${b}: public access fully blocked" "$(aws s3api get-public-access-block --bucket "$bucket" --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]' --output text 2>/dev/null)" "True	True	True	True"
    chk "${b}: versioning" "$(aws s3api get-bucket-versioning --bucket "$bucket" --query Status --output text 2>/dev/null)" "Enabled"
    aws s3api get-bucket-policy --bucket "$bucket" --query Policy --output text 2>/dev/null | grep -q '"aws:SecureTransport":"false"' \
      && ok "${b}: TLS-only policy" || bad "${b}: TLS-only policy missing"
    tags="$(aws s3api get-bucket-tagging --bucket "$bucket" --query 'TagSet[?Key==`tenant`||Key==`environment`||Key==`owner`].[Key,Value]' --output text 2>/dev/null | sort | tr '\n\t' ';=')"
    [[ "$tags" == "environment=${env};owner="*";tenant=${tenant};" ]] && ok "${b}: tags tenant/environment/owner" || bad "${b}: tags ($tags)"
  done

  trail="${name}-data-events"
  chk "data-event trail logging" "$(aws cloudtrail get-trail-status --name "$trail" --query IsLogging --output text 2>/dev/null)" "True"
  chk "data-event trail encrypted with tenant CMK" "$(aws cloudtrail describe-trails --trail-name-list "$trail" --query 'trailList[0].KmsKeyId' --output text 2>/dev/null)" "$key_arn"

  secret="${name}/eia-api-key"
  chk "secret encrypted with tenant CMK" "$(aws secretsmanager describe-secret --secret-id "$secret" --query KmsKeyId --output text 2>/dev/null)" "$key_arn"
  # Only metadata: confirms a value was loaded without ever reading it.
  versions="$(aws secretsmanager describe-secret --secret-id "$secret" --query 'length(keys(VersionIdsToStages || `{}`))' --output text 2>/dev/null)"
  [[ "${versions:-0}" -ge 1 ]] && ok "secret has a value loaded (${versions} version/s, value not read)" || bad "secret has no value: run make put-secret TENANT=${dep}"

  budget="$(aws budgets describe-budget --account-id "$A" --budget-name "${name}-monthly" --query 'Budget.[BudgetLimit.Amount,CostFilters.TagKeyValue[0]]' --output text 2>/dev/null)"
  chk "budget limit and tenant filter" "$budget" "5.0	user:tenant\$${tenant}"
  chk "budget notifications (80% actual, 100% forecast)" "$(aws budgets describe-notifications-for-budget --account-id "$A" --budget-name "${name}-monthly" --query 'length(Notifications)' --output text 2>/dev/null)" "2"
done

echo "== account"
chk "account trail logging" "$(aws cloudtrail get-trail-status --name op-account-management --query IsLogging --output text 2>/dev/null)" "True"
chk "account trail multi-region" "$(aws cloudtrail describe-trails --trail-name-list op-account-management --query 'trailList[0].IsMultiRegionTrail' --output text 2>/dev/null)" "True"
chk "account-wide S3 Block Public Access" "$(aws s3control get-public-access-block --account-id "$A" --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]' --output text 2>/dev/null)" "True	True	True	True"

echo; [[ $FAIL -eq 0 ]] && echo "ALL CHECKS PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
