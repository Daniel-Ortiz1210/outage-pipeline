#!/usr/bin/env bash
# One-time (idempotent) bootstrap of an AWS account for Outage Pipeline.
# Usage: AWS_PROFILE=outage-admin ./bootstrap/bootstrap.sh
#
# First run : bucket doesn't exist -> apply with local state -> migrate state into it.
# Later runs: bucket exists        -> normal init/apply against remote state.
set -euo pipefail
cd "$(dirname "$0")"

REGION="${AWS_REGION:-us-east-1}"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
BUCKET="op-tfstate-${ACCOUNT}-${REGION}"
BACKEND_ARGS=(-backend-config="bucket=${BUCKET}" -backend-config="region=${REGION}")
echo "Account ${ACCOUNT} | region ${REGION} | state bucket ${BUCKET}"

if aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  echo "State bucket exists: running against remote state."
  terraform init -input=false -reconfigure "${BACKEND_ARGS[@]}"
  terraform apply -input=false -var "region=${REGION}"
  exit 0
fi

echo "First run: creating the state bucket with local state."
mv backend.tf backend.tf.off
trap '[[ -f backend.tf.off ]] && mv backend.tf.off backend.tf' EXIT
terraform init -input=false -reconfigure
terraform apply -input=false -var "region=${REGION}"

echo "Migrating bootstrap state into s3://${BUCKET}/bootstrap/terraform.tfstate"
mv backend.tf.off backend.tf
terraform init -input=false -migrate-state -force-copy "${BACKEND_ARGS[@]}"
rm -f terraform.tfstate terraform.tfstate.backup # now lives in S3 (versioned)
echo "Bootstrap complete."
