#!/usr/bin/env bash
# Proves what the CI roles can and cannot do, against the deployed account,
# without running GitHub Actions:
#   1. trust: only GitHub OIDC tokens for this repo/trigger can assume them
#   2. permissions: IAM policy simulation of the effective policies
#      (managed + inline, explicit Denies included) for representative actions
#   AWS_PROFILE=outage-admin scripts/prove_ci_roles.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/aws_env.sh" # AWS_PROFILE/AWS_REGION from .env unless already set
export AWS_REGION="${AWS_REGION:-us-east-1}"
A="$(aws sts get-caller-identity --query Account --output text)"
FAIL=0
row() { printf '%-11s %-70s %-13s %-13s %s\n' "$@"; }

echo "CI role proof — account ${A} — $(date -u +%FT%TZ)"
echo
echo "== Trust policies (who may assume)"
for r in op-ci-plan op-ci-apply; do
  aws iam get-role --role-name "$r" --query 'Role.AssumeRolePolicyDocument.Statement[0].{action:Action,federated:Principal.Federated,aud:Condition.StringEquals."token.actions.githubusercontent.com:aud",sub:Condition.StringEquals."token.actions.githubusercontent.com:sub"}' --output json \
    | jq -c --arg r "$r" '{role:$r} + .'
done
echo
echo "== Assuming without a GitHub OIDC token"
for r in op-ci-plan op-ci-apply; do
  out="$(aws sts assume-role --role-arn "arn:aws:iam::${A}:role/$r" --role-session-name prove 2>&1)"
  grep -q AccessDenied <<<"$out" && v=DENIED || { v="ALLOWED?!"; FAIL=1; }
  row "$r" "sts:AssumeRole with admin credentials (no web identity)" "expect DENIED" "$v" ""
  out="$(aws sts assume-role-with-web-identity --role-arn "arn:aws:iam::${A}:role/$r" --role-session-name prove --web-identity-token "eyJhbGciOiJub25lIn0.e30." 2>&1)"
  grep -qE 'InvalidIdentityToken|AccessDenied' <<<"$out" && v=DENIED || { v="ALLOWED?!"; FAIL=1; }
  row "$r" "sts:AssumeRoleWithWebIdentity with a forged token" "expect DENIED" "$v" ""
done

sim() { # role expected action resource description
  local got
  got="$(aws iam simulate-principal-policy --policy-source-arn "arn:aws:iam::${A}:role/$1" \
    --action-names "$3" --resource-arns "$4" --query 'EvaluationResults[0].EvalDecision' --output text 2>&1)"
  local mark=ok; [[ "$got" == "$2" || ( "$2" == denied && "$got" == *Deny ) ]] || { mark=MISMATCH; FAIL=1; }
  row "${1#op-ci-}" "$5" "$2" "$got" "$mark"
}
raw="arn:aws:s3:::op-acme-dev-raw-${A}"; cur="arn:aws:s3:::op-acme-dev-curated-${A}"
state="arn:aws:s3:::op-tfstate-${A}-${AWS_REGION}"
key="$(aws kms describe-key --key-id alias/op-acme-dev --query KeyMetadata.Arn --output text)"
secret="$(aws secretsmanager describe-secret --secret-id op-acme-dev/eia-api-key --query ARN --output text)"

echo
echo "== op-ci-plan: describe everything, read no data"
row ROLE CHECK EXPECT GOT RESULT
sim op-ci-plan allowed s3:GetBucketPolicy "$raw" "s3:GetBucketPolicy on the raw bucket (config)"
sim op-ci-plan allowed kms:GetKeyPolicy "$key" "kms:GetKeyPolicy on the tenant key"
sim op-ci-plan allowed lambda:GetFunction "arn:aws:lambda:${AWS_REGION}:${A}:function:op-acme-dev-extract" "lambda:GetFunction"
sim op-ci-plan allowed s3:GetObject "${state}/tenants/acme-dev/terraform.tfstate" "s3:GetObject on the tenant state file"
sim op-ci-plan allowed s3:PutObject "${state}/tenants/acme-dev/terraform.tfstate.tflock" "s3:PutObject on the state lock"
sim op-ci-plan denied  s3:PutObject "${state}/tenants/acme-dev/terraform.tfstate" "s3:PutObject on the state file (plan never writes state)"
sim op-ci-plan denied  s3:GetObject "${raw}/route=us/run_id=x/page=00001.json" "s3:GetObject raw page"
sim op-ci-plan denied  s3:GetObject "${cur}/iceberg/facility_outages/data/x.parquet" "s3:GetObject curated Parquet file"
sim op-ci-plan denied  kms:Decrypt "$key" "kms:Decrypt with the tenant key"
sim op-ci-plan denied  secretsmanager:GetSecretValue "$secret" "secretsmanager:GetSecretValue (EIA key)"
sim op-ci-plan denied  athena:GetQueryResults "arn:aws:athena:${AWS_REGION}:${A}:workgroup/op-acme-dev-analyst" "athena:GetQueryResults"
sim op-ci-plan denied  logs:FilterLogEvents "arn:aws:logs:${AWS_REGION}:${A}:log-group:/aws/lambda/op-acme-dev-transform:*" "logs:FilterLogEvents"
sim op-ci-plan denied  sqs:ReceiveMessage "arn:aws:sqs:${AWS_REGION}:${A}:op-acme-dev-dlq" "sqs:ReceiveMessage on the DLQ"
sim op-ci-plan denied  iam:CreateRole "arn:aws:iam::${A}:role/anything" "iam:CreateRole (no writes at all)"

echo
echo "== op-ci-apply: deploy tenants, within guardrails"
row ROLE CHECK EXPECT GOT RESULT
sim op-ci-apply allowed iam:CreateRole "arn:aws:iam::${A}:role/op-acme-dev-newrole" "iam:CreateRole for a tenant role"
sim op-ci-apply allowed lambda:UpdateFunctionCode "arn:aws:lambda:${AWS_REGION}:${A}:function:op-acme-dev-extract" "lambda:UpdateFunctionCode"
sim op-ci-apply allowed kms:PutKeyPolicy "$key" "kms:PutKeyPolicy on the tenant key"
sim op-ci-apply allowed s3:PutObject "${state}/tenants/acme-dev/terraform.tfstate" "s3:PutObject on the tenant state file"
sim op-ci-apply denied  secretsmanager:GetSecretValue "$secret" "secretsmanager:GetSecretValue (EIA key)"
sim op-ci-apply denied  secretsmanager:PutSecretValue "$secret" "secretsmanager:PutSecretValue (EIA key)"
sim op-ci-apply denied  iam:CreateUser "arn:aws:iam::${A}:user/ci-backdoor" "iam:CreateUser"
sim op-ci-apply denied  iam:CreateAccessKey "arn:aws:iam::${A}:user/dany" "iam:CreateAccessKey"
sim op-ci-apply denied  iam:UpdateAssumeRolePolicy "arn:aws:iam::${A}:role/op-ci-apply" "iam:UpdateAssumeRolePolicy on its own role"
sim op-ci-apply denied  iam:AttachRolePolicy "arn:aws:iam::${A}:role/op-ci-plan" "iam:AttachRolePolicy on op-ci-plan"
sim op-ci-apply denied  iam:DeleteOpenIDConnectProvider "arn:aws:iam::${A}:oidc-provider/token.actions.githubusercontent.com" "iam:DeleteOpenIDConnectProvider"
sim op-ci-apply denied  s3:DeleteBucket "$state" "s3:DeleteBucket on the state bucket"
sim op-ci-apply denied  s3:PutBucketPolicy "$state" "s3:PutBucketPolicy on the state bucket"
sim op-ci-apply denied  cloudtrail:StopLogging "arn:aws:cloudtrail:${AWS_REGION}:${A}:trail/op-account-management" "cloudtrail:StopLogging on the account trail"
sim op-ci-apply denied  s3:PutAccountPublicAccessBlock "*" "s3:PutAccountPublicAccessBlock"

echo
[[ $FAIL -eq 0 ]] && echo "ALL CHECKS MATCH" || { echo "MISMATCHES FOUND"; exit 1; }
