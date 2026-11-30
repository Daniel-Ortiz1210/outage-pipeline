#!/usr/bin/env bash
# Adds AWS CLI profiles for every persona of every tenant deployment to
# ~/.aws/config, built from the account you are signed in to right now.
#
#   scripts/setup_persona_profiles.sh                  all deployments in deploy/tenants/
#   scripts/setup_persona_profiles.sh acme-dev         only these deployments
#   scripts/setup_persona_profiles.sh --dry-run        print what would be written
#   scripts/setup_persona_profiles.sh --check          also assume each role to prove it works
#
# For each <deployment> and persona (analyst, viewer, operator) it writes:
#   [profile op-<deployment>-<persona>]
#   role_arn       = arn:aws:iam::<signed-in account>:role/op-<deployment>-<persona>
#   source_profile = <your current profile>
#   region         = <your region>
# using `aws configure set`, so it is idempotent and leaves other profiles alone.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/aws_env.sh" # AWS_PROFILE/AWS_REGION from .env unless already set
cd "$(dirname "$0")/.."

dry=0 check=0 deps=()
for a in "$@"; do
  case "$a" in
    --dry-run) dry=1 ;;
    --check)   check=1 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    -*) echo "unknown option $a" >&2; exit 2 ;;
    *)  deps+=("$a") ;;
  esac
done
if [[ ${#deps[@]} -eq 0 ]]; then
  for f in deploy/tenants/*.tfvars; do deps+=("$(basename "$f" .tfvars)"); done
fi

src="${AWS_PROFILE:-}"
[[ -n "$src" ]] || { echo "No source profile: set AWS_PROFILE in .env or export it (persona roles are assumed from it)." >&2; exit 1; }
if [[ "$src" == op-*-analyst || "$src" == op-*-viewer || "$src" == op-*-operator ]]; then
  echo "The active profile ($src) is a persona profile; use your admin profile as the source." >&2; exit 1
fi
account="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" \
  || { echo "Not signed in with profile '$src'. Run: aws login --profile $src" >&2; exit 1; }
region="${AWS_REGION:-us-east-1}"
echo "Signed in as profile '${src}' in account ${account} (${region})"
[[ $dry -eq 1 ]] && echo "(dry run: nothing is written)"

for d in "${deps[@]}"; do
  [[ -f "deploy/tenants/${d}.tfvars" ]] || { echo "unknown deployment '${d}' (no deploy/tenants/${d}.tfvars)" >&2; exit 2; }
  for p in analyst viewer operator; do
    name="op-${d}-${p}"
    arn="arn:aws:iam::${account}:role/${name}"
    if [[ $dry -eq 1 ]]; then
      printf '  [profile %s]  role_arn=%s  source_profile=%s  region=%s\n' "$name" "$arn" "$src" "$region"
      continue
    fi
    aws configure set role_arn "$arn" --profile "$name"
    aws configure set source_profile "$src" --profile "$name"
    aws configure set region "$region" --profile "$name"
    status="written"
    if [[ $check -eq 1 ]]; then
      if who="$(AWS_PROFILE="$name" aws sts get-caller-identity --query Arn --output text 2>&1)"; then
        role="${who#*:assumed-role/}"; status="written, assumes OK as ${role%%/*}"
      else
        status="written, CANNOT assume yet (role deployed? $(tr '\n' ' ' <<<"$who" | cut -c1-80))"
      fi
    fi
    printf '  %-28s %s\n' "$name" "$status"
  done
done
[[ $dry -eq 1 ]] || echo "Use one with: AWS_PROFILE=op-<deployment>-<persona> <command>   (list: aws configure list-profiles)"
