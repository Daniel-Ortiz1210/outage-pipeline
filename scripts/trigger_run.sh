#!/usr/bin/env bash
# On-demand pipeline run (the Operator's trigger, US06).
#   scripts/trigger_run.sh <deployment> [--start YYYY-MM-DD] [--end YYYY-MM-DD] [--wait]
# Without dates: the default trailing window. --wait polls until the run ends
# and prints its status and output (or the error and the failed step).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/aws_env.sh" # AWS_PROFILE/AWS_REGION from .env unless already set
dep="${1:?usage: $0 <deployment> [--start D] [--end D] [--wait]}"; shift
start="" end="" wait=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --start) start="$2"; shift 2 ;;
    --end)   end="$2";   shift 2 ;;
    --wait)  wait=1;     shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done

account="$(aws sts get-caller-identity --query Account --output text)"
region="${AWS_REGION:-us-east-1}"
sm="arn:aws:states:${region}:${account}:stateMachine:op-${dep}-pipeline"
name="manual-$(date -u +%Y%m%dT%H%M%SZ)"
input="$(jq -cn --arg s "$start" --arg e "$end" \
  '(if $s != "" then {start:$s} else {} end) + (if $e != "" then {end:$e} else {} end)')"

arn="$(aws stepfunctions start-execution --state-machine-arn "$sm" --name "$name" \
  --input "$input" --query executionArn --output text)"
echo "started run_id=${name} input=${input}"
echo "  ${arn}"
[[ $wait -eq 1 ]] || exit 0

while :; do
  status="$(aws stepfunctions describe-execution --execution-arn "$arn" --query status --output text)"
  [[ "$status" == "RUNNING" ]] || break
  sleep 5
done
echo "status=${status}"
if [[ "$status" == "SUCCEEDED" ]]; then
  aws stepfunctions describe-execution --execution-arn "$arn" --query output --output text | jq .
else
  aws stepfunctions describe-execution --execution-arn "$arn" --query '{error:error,cause:cause}' --output json
  exit 1
fi
