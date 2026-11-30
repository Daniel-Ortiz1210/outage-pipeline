#!/usr/bin/env bash
# Proves the persona access matrix against the DEPLOYED account (Part 3).
# Assumes each persona role of <deployment> and tries every access path:
# Athena (per table and per workgroup), S3 directly (get + list), Glue,
# other personas' query results, operational APIs, and the other tenant.
# Prints EXPECTED vs GOT for each check; exits 1 on any mismatch.
#
#   AWS_PROFILE=outage-admin scripts/prove_denials.sh acme-dev globex-prod
#
# Note: the operator check starts one real (small, us-only) pipeline run.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/aws_env.sh" # AWS_PROFILE/AWS_REGION from .env unless already set
dep="${1:?usage: $0 <deployment> <other-deployment>}"
other="${2:?usage: $0 <deployment> <other-deployment>}"
export AWS_REGION="${AWS_REGION:-us-east-1}"
A="$(aws sts get-caller-identity --query Account --output text)"
db="op_${dep//-/_}"; odb="op_${other//-/_}"
curated="op-${dep}-curated-${A}"; raw="op-${dep}-raw-${A}"; results="op-${dep}-athena-results-${A}"
ocurated="op-${other}-curated-${A}"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
FAIL=0

# ------------------------------------------------------------ helpers
first_key() { # bucket prefix -> first object key (as admin, to have real targets)
  aws s3api list-objects-v2 --bucket "$1" --prefix "$2" --max-items 1 \
    --query 'Contents[0].Key' --output text 2>/dev/null | head -1
}

assume() { # persona -> credentials file
  local f="$tmp/$1.env"
  if [[ ! -f "$f" ]]; then
    aws sts assume-role --role-arn "arn:aws:iam::${A}:role/op-${dep}-$1" \
      --role-session-name "prove-denials-$1" --duration-seconds 900 \
      --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text \
      | awk '{print "AWS_ACCESS_KEY_ID="$1"\nAWS_SECRET_ACCESS_KEY="$2"\nAWS_SESSION_TOKEN="$3}' >"$f"
  fi
  echo "$f"
}

as_role() { # persona cmd... : run an AWS CLI command as that persona
  local f; f="$(assume "$1")"; shift
  env -u AWS_PROFILE $(cat "$f") "$@"
}

classify() { # exit-code stderr-file -> ALLOW | DENY | ERROR:<msg>
  if [[ "$1" -eq 0 ]]; then echo ALLOW
  elif grep -qiE 'AccessDenied|not authorized|Unauthorized|Forbidden|\(403\)|Insufficient (Lake Formation )?permission|explicit deny' "$2"; then echo DENY
  else echo "ERROR:$(tr '\n' ' ' <"$2" | cut -c1-150)"; fi
}

run_cli() { # persona cmd... -> verdict
  local p="$1"; shift
  as_role "$p" "$@" >/dev/null 2>"$tmp/err"
  classify $? "$tmp/err"
}

run_athena() { # persona deployment workgroup database sql -> verdict
  local p="$1" d="$2" wg="$3" database="$4" sql="$5" qid state
  qid="$(as_role "$p" aws athena start-query-execution --work-group "op-${d}-${wg}" \
    --query-execution-context "Database=${database}" --query-string "$sql" \
    --query QueryExecutionId --output text 2>"$tmp/err")" || { classify 1 "$tmp/err"; return; }
  while :; do
    state="$(as_role "$p" aws athena get-query-execution --query-execution-id "$qid" \
      --query 'QueryExecution.Status.[State,StateChangeReason]' --output text 2>"$tmp/err")"
    case "$state" in
      SUCCEEDED*) echo ALLOW; return ;;
      FAILED*|CANCELLED*)
        # When Glue denies GetTable, Athena reports TABLE_NOT_FOUND instead of
        # AccessDenied, so a denied caller can't even learn the table exists.
        # The analyst ALLOW rows prove these tables do exist, so here it is a denial.
        if [[ "$state" == *TABLE_NOT_FOUND* ]]; then echo DENY; return; fi
        echo "$state" >"$tmp/err"; classify 1 "$tmp/err"; return ;;
      "") classify 1 "$tmp/err"; return ;;
    esac
    sleep 1
  done
}

check() { # persona expected description verdict
  local mark="ok"
  [[ "$4" == "$2" ]] || { mark="MISMATCH"; FAIL=1; }
  printf '%-9s %-62s %-6s %-6s %s\n' "$1" "$3" "$2" "${4%%:*}" "$mark"
  [[ "$4" == ERROR:* ]] && printf '          %s\n' "${4#ERROR:}"
}

# ------------------------------------------------------- real targets
nat_file="$(first_key "$curated" iceberg/national_outages/data/)"
fac_file="$(first_key "$curated" iceberg/facility_outages/data/)"
raw_file="$(first_key "$raw" route=us/)"
onat_file="$(first_key "$ocurated" iceberg/national_outages/data/)"
for v in nat_file fac_file raw_file onat_file; do
  [[ -n "${!v}" && "${!v}" != None ]] || { echo "no object found for $v: run the pipeline in both tenants first"; exit 2; }
done

echo "Persona access matrix for ${dep} (other tenant: ${other}) — $(date -u +%FT%TZ)"
printf '%-9s %-62s %-6s %-6s %s\n' PERSONA CHECK EXPECT GOT RESULT

# --------------------------------------------------------------- analyst
P=analyst
for t in national_outages facility_outages generator_outages fleet_offline_share; do
  check $P ALLOW "athena: SELECT ${t}" "$(run_athena $P "$dep" analyst "$db" "SELECT count(*) FROM ${t}")"
done
anl_result="$(first_key "$results" analyst/)" # created by the queries above
check $P DENY  "athena: SELECT staging_us (pipeline-internal)" "$(run_athena $P "$dep" analyst "$db" "SELECT count(*) FROM staging_us WHERE run_id = 'x'")"
check $P DENY  "athena: query through the viewer workgroup" "$(run_athena $P "$dep" viewer "$db" "SELECT 1")"
check $P ALLOW "s3: GetObject facility Iceberg file" "$(run_cli $P aws s3api get-object --bucket "$curated" --key "$fac_file" "$tmp/o")"
check $P DENY  "s3: GetObject raw page" "$(run_cli $P aws s3api get-object --bucket "$raw" --key "$raw_file" "$tmp/o")"
check $P DENY  "states: StartExecution (operator-only)" "$(run_cli $P aws stepfunctions start-execution --state-machine-arn "arn:aws:states:${AWS_REGION}:${A}:stateMachine:op-${dep}-pipeline")"
check $P DENY  "cross-tenant: athena in ${other} analyst workgroup" "$(run_athena $P "$other" analyst "$odb" "SELECT count(*) FROM national_outages")"
check $P DENY  "cross-tenant: s3 GetObject ${other} national file" "$(run_cli $P aws s3api get-object --bucket "$ocurated" --key "$onat_file" "$tmp/o")"

# ---------------------------------------------------------------- viewer
P=viewer
check $P ALLOW "athena: SELECT national_outages" "$(run_athena $P "$dep" viewer "$db" "SELECT count(*) FROM national_outages")"
check $P ALLOW "athena: SELECT fleet_offline_share (US09)" "$(run_athena $P "$dep" viewer "$db" "SELECT count(*) FROM fleet_offline_share")"
check $P DENY  "athena: SELECT facility_outages" "$(run_athena $P "$dep" viewer "$db" "SELECT count(*) FROM facility_outages")"
check $P DENY  "athena: SELECT generator_outages" "$(run_athena $P "$dep" viewer "$db" "SELECT count(*) FROM generator_outages")"
check $P DENY  "athena: national JOIN facility (detail via join)" "$(run_athena $P "$dep" viewer "$db" "SELECT count(*) FROM national_outages n JOIN facility_outages f ON f.period = n.period")"
check $P DENY  "athena: query through the analyst workgroup" "$(run_athena $P "$dep" analyst "$db" "SELECT count(*) FROM national_outages")"
check $P DENY  "glue: GetTable facility_outages" "$(run_cli $P aws glue get-table --database-name "$db" --name facility_outages)"
check $P DENY  "glue: GetTable generator_outages" "$(run_cli $P aws glue get-table --database-name "$db" --name generator_outages)"
check $P ALLOW "s3: GetObject national Iceberg file" "$(run_cli $P aws s3api get-object --bucket "$curated" --key "$nat_file" "$tmp/o")"
check $P DENY  "s3: GetObject facility Iceberg file (direct, bypassing SQL)" "$(run_cli $P aws s3api get-object --bucket "$curated" --key "$fac_file" "$tmp/o")"
check $P DENY  "s3: ListBucket iceberg/generator_outages/" "$(run_cli $P aws s3api list-objects-v2 --bucket "$curated" --prefix iceberg/generator_outages/ --max-items 1)"
check $P DENY  "s3: GetObject raw page" "$(run_cli $P aws s3api get-object --bucket "$raw" --key "$raw_file" "$tmp/o")"
check $P DENY  "s3: GetObject analyst's query result" "$(run_cli $P aws s3api get-object --bucket "$results" --key "$anl_result" "$tmp/o")"
check $P DENY  "logs: FilterLogEvents on the transform log group" "$(run_cli $P aws logs filter-log-events --log-group-name "/aws/lambda/op-${dep}-transform" --limit 1)"
check $P DENY  "states: ListExecutions (run history)" "$(run_cli $P aws stepfunctions list-executions --state-machine-arn "arn:aws:states:${AWS_REGION}:${A}:stateMachine:op-${dep}-pipeline" --max-items 1)"
check $P DENY  "cross-tenant: athena in ${other} viewer workgroup" "$(run_athena $P "$other" viewer "$odb" "SELECT count(*) FROM national_outages")"
check $P DENY  "cross-tenant: s3 GetObject ${other} national file" "$(run_cli $P aws s3api get-object --bucket "$ocurated" --key "$onat_file" "$tmp/o")"

# -------------------------------------------------------------- operator
P=operator
sm="arn:aws:states:${AWS_REGION}:${A}:stateMachine:op-${dep}-pipeline"
dlq="https://sqs.${AWS_REGION}.amazonaws.com/${A}/op-${dep}-dlq"
check $P ALLOW "states: StartExecution (on-demand run, us only)" "$(run_cli $P aws stepfunctions start-execution --state-machine-arn "$sm" --name "prove-denials-$(date -u +%Y%m%dT%H%M%SZ)" --input '{"routes":["us"]}')"
check $P ALLOW "states: ListExecutions" "$(run_cli $P aws stepfunctions list-executions --state-machine-arn "$sm" --max-items 1)"
check $P ALLOW "cloudwatch: DescribeAlarms" "$(run_cli $P aws cloudwatch describe-alarms --max-records 1)"
check $P ALLOW "sqs: GetQueueAttributes on the DLQ" "$(run_cli $P aws sqs get-queue-attributes --queue-url "$dlq" --attribute-names ApproximateNumberOfMessages)"
check $P ALLOW "logs: FilterLogEvents on the extract log group" "$(run_cli $P aws logs filter-log-events --log-group-name "/aws/lambda/op-${dep}-extract" --limit 1)"
check $P DENY  "s3: GetObject national Iceberg file" "$(run_cli $P aws s3api get-object --bucket "$curated" --key "$nat_file" "$tmp/o")"
check $P DENY  "s3: ListBucket raw" "$(run_cli $P aws s3api list-objects-v2 --bucket "$raw" --max-items 1)"
check $P DENY  "athena: SELECT national_outages" "$(run_athena $P "$dep" viewer "$db" "SELECT count(*) FROM national_outages")"
check $P DENY  "glue: GetTable national_outages" "$(run_cli $P aws glue get-table --database-name "$db" --name national_outages)"
check $P DENY  "kms: GenerateDataKey with the tenant data key" "$(run_cli $P aws kms generate-data-key --key-id "alias/op-${dep}" --key-spec AES_256)"
check $P DENY  "secretsmanager: GetSecretValue (EIA key)" "$(run_cli $P aws secretsmanager get-secret-value --secret-id "op-${dep}/eia-api-key")"

echo
[[ $FAIL -eq 0 ]] && echo "ALL CHECKS MATCH THE EXPECTED MATRIX" || { echo "MISMATCHES FOUND"; exit 1; }
