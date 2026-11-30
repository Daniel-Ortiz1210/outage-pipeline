#!/usr/bin/env bash
# Full teardown of the account bootstrap (state bucket + GitHub OIDC provider).
# Run LAST, after every tenant and the shared layer are destroyed.
# Usage: AWS_PROFILE=outage-admin ./bootstrap/destroy.sh
#
# The reverse of bootstrap.sh's chicken-and-egg: the bucket holds its own state.
#   1. refuse if any other layer still has state in the bucket
#   2. move the bootstrap state back to a local file
#   3. empty the bucket (every version and delete marker: it is versioned)
#   4. terraform destroy with the local state, then remove the local state
set -euo pipefail
cd "$(dirname "$0")"

REGION="${AWS_REGION:-us-east-1}"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
BUCKET="op-tfstate-${ACCOUNT}-${REGION}"
echo "Account ${ACCOUNT} | region ${REGION} | state bucket ${BUCKET}"

# terraform destroy leaves an EMPTY state file behind, so the test is "does any
# other layer's state still manage resources", not "does the file exist".
blocking=""
for key in $(aws s3api list-objects-v2 --bucket "$BUCKET" --query 'Contents[].Key' --output text \
             | tr '\t' '\n' | grep -v '^bootstrap/' | grep -v '^None$' || true); do
  case "$key" in
    *.tflock) blocking+="  ${key} (a terraform run holds the lock)"$'\n' ;;
    *.tfstate)
      n="$(aws s3 cp "s3://${BUCKET}/${key}" - | jq '.resources | length')"
      [[ "$n" == "0" ]] || blocking+="  ${key} (${n} resources)"$'\n' ;;
  esac
done
if [[ -n "$blocking" ]]; then
  echo "Refusing: other layers still manage resources. Destroy them first:"
  printf '%s' "$blocking"
  echo "(make destroy TENANT=<each>, then make shared-destroy)"
  exit 1
fi

read -r -p "Destroy the state bucket ${BUCKET} and the GitHub OIDC provider? Type the bucket name: " answer
[[ "$answer" == "$BUCKET" ]] || { echo "Aborted."; exit 1; }

echo "Moving bootstrap state from S3 to a local file"
terraform init -input=false -reconfigure \
  -backend-config="bucket=${BUCKET}" -backend-config="region=${REGION}" >/dev/null
mv backend.tf backend.tf.off
trap '[[ -f backend.tf.off ]] && mv backend.tf.off backend.tf' EXIT
terraform init -input=false -migrate-state -force-copy >/dev/null
[[ -s terraform.tfstate ]] || { echo "Local state missing after migration: aborting."; exit 1; }

echo "Emptying ${BUCKET} (all versions and delete markers)"
while :; do
  batch="$(aws s3api list-object-versions --bucket "$BUCKET" --max-items 1000 --output json \
    | jq -c '{Objects: ([.Versions[]?, .DeleteMarkers[]?] | map({Key, VersionId}))}')"
  [[ "$(jq '.Objects | length' <<<"$batch")" -gt 0 ]] || break
  aws s3api delete-objects --bucket "$BUCKET" --delete "$(jq -c '. + {Quiet: true}' <<<"$batch")" >/dev/null
done

terraform destroy -input=false -var "region=${REGION}"
rm -f terraform.tfstate terraform.tfstate.backup
echo "Bootstrap destroyed. Running bootstrap.sh again recreates it from scratch."
