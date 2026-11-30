#!/usr/bin/env bash
# Runs one SQL statement in a tenant's Athena workgroup and prints the result
# as TSV. Usage: scripts/athena_query.sh <deployment> <workgroup> "<sql>"
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/aws_env.sh" # AWS_PROFILE/AWS_REGION from .env unless already set
dep="$1"; wg="$2"; sql="$3"
db="op_${dep//-/_}"
qid="$(aws athena start-query-execution --work-group "op-${dep}-${wg}" \
  --query-execution-context Database="$db" --query-string "$sql" \
  --query QueryExecutionId --output text)"
while :; do
  state="$(aws athena get-query-execution --query-execution-id "$qid" \
    --query 'QueryExecution.Status.[State,StateChangeReason]' --output text)"
  case "$state" in
    SUCCEEDED*) break ;;
    FAILED*|CANCELLED*) echo "query $qid: $state" >&2; exit 1 ;;
  esac
  sleep 1
done
aws athena get-query-results --query-execution-id "$qid" \
  --query 'ResultSet.Rows[].Data[].VarCharValue' --output json \
  | jq -r --argjson n "$(aws athena get-query-results --query-execution-id "$qid" --query 'length(ResultSet.ResultSetMetadata.ColumnInfo)')" \
      '[_nwise($n)] | .[] | @tsv'
