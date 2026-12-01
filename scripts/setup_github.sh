#!/usr/bin/env bash
# One-time GitHub configuration for the CI/CD workflow (run by the repo owner).
#   AWS_PROFILE=outage-admin scripts/setup_github.sh
# Creates/updates:
#   environment "dev"   deployments from main only
#   environment "prod"  deployments from main only + you as required reviewer
#   variable AWS_ACCOUNT_ID   (used to build the CI role ARNs; not secret)
#   secret   ALERT_EMAIL      read from .env and piped over stdin (never echoed)
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/aws_env.sh" # AWS_PROFILE/AWS_REGION from .env unless already set
cd "$(dirname "$0")/.."
repo="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
me="$(gh api user --jq .id)"
account="$(aws sts get-caller-identity --query Account --output text)"
echo "Configuring ${repo} (reviewer: $(gh api user --jq .login), AWS account ${account})"

env_put() { # name reviewers-json
  gh api -X PUT "repos/${repo}/environments/$1" --input - >/dev/null <<EOF
{"reviewers": $2, "deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
EOF
  gh api "repos/${repo}/environments/$1/deployment-branch-policies" --jq '.branch_policies[].name' | grep -qx main \
    || gh api -X POST "repos/${repo}/environments/$1/deployment-branch-policies" -f name=main -f type=branch >/dev/null
  echo "  environment $1: main only$( [[ "$2" != "[]" ]] && echo ', required reviewer')"
}
env_put dev  '[]'
env_put prod "[{\"type\": \"User\", \"id\": ${me}}]"

echo "  OIDC subject prefix: $(gh api "repos/${repo}/actions/oidc/customization/sub" --jq .sub_claim_prefix) (bootstrap var github_oidc_sub_prefix must match)"
gh variable set AWS_ACCOUNT_ID --body "$account" >/dev/null && echo "  variable AWS_ACCOUNT_ID set"
email="$(grep -E '^ALERT_EMAIL=' .env | cut -d= -f2- | tr -d '\r[:space:]')"
[[ -n "$email" ]] || { echo "ALERT_EMAIL missing in .env"; exit 1; }
printf '%s' "$email" | gh secret set ALERT_EMAIL >/dev/null && echo "  secret ALERT_EMAIL set (from .env, not printed)"
