#!/usr/bin/env bash
# Records real EIA API responses as test fixtures (tests/fixtures/).
#
# Key resolution: $EIA_API_KEY, else EIA_API_KEY from the git-ignored .env,
# else a silent prompt. The key is never echoed, never written to disk by this
# script, and scrubbed from every saved response.
#
# Behaviour on failure (mirrors what the extractor must do):
#   5xx / timeouts -> retried with exponential backoff, then abort
#   429            -> abort, print Retry-After (don't sleep for hours)
#   403 on a real route -> abort: the key is wrong, saving it would poison tests
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/tests/fixtures"
BASE="https://api.eia.gov/v2/nuclear-outages"
MAX_ATTEMPTS=4
TIMEOUT=90
mkdir -p "$OUT"

if [[ -z "${EIA_API_KEY:-}" && -f "$ROOT/.env" ]]; then
  EIA_API_KEY="$(grep -E '^EIA_API_KEY=' "$ROOT/.env" | head -1 | cut -d= -f2- | tr -d '\r[:space:]')"
fi
if [[ -z "${EIA_API_KEY:-}" ]]; then
  read -rsp "EIA API key: " EIA_API_KEY; echo
fi
export EIA_API_KEY

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# save <name> <status> <body-file> : scrub key, wrap with status, write fixture
save() {
  python3 -I - "$2" "$3" "$OUT/$1.json" <<'PY'
import json, os, sys
code, src, dst = int(sys.argv[1]), sys.argv[2], sys.argv[3]
raw = open(src, encoding="utf-8", errors="replace").read()
for k in {os.environ["EIA_API_KEY"], os.environ.get("FIXTURE_KEY", "")} - {""}:
    raw = raw.replace(k, "REDACTED")
try:
    body = json.loads(raw)
except json.JSONDecodeError:
    body = {"_non_json_body": raw[:2000]}  # e.g. CDN HTML error pages
json.dump({"status_code": code, "body": body}, open(dst, "w"), indent=1)
PY
  printf '  %-28s HTTP %s\n' "$1.json" "$2"
}

# call <query> -> sets CODE, body in $TMP/body ; 000 means timeout/network error
call() {
  CODE=$(curl -sg -m "$TIMEOUT" -D "$TMP/headers" -o "$TMP/body" -w '%{http_code}' \
    "${BASE}/$1&api_key=${FIXTURE_KEY:-$EIA_API_KEY}" || true)
  [[ -f "$TMP/body" ]] || : > "$TMP/body"
}

# fetch <name> <query> : happy-path fixture with retry/abort rules
fetch() {
  local name="$1" query="$2" attempt=1 delay=2
  while :; do
    call "$query"
    case "$CODE" in
      200) save "$name" "$CODE" "$TMP/body"; return 0 ;;
      403) echo "ABORT: HTTP 403 on $name - the API key was rejected. Check .env." >&2; exit 2 ;;
      429) echo "ABORT: rate limited (Retry-After: $(grep -i '^retry-after' "$TMP/headers" | tr -d '\r' | cut -d' ' -f2)s)." >&2; exit 3 ;;
      000|5??)
        if (( attempt >= MAX_ATTEMPTS )); then
          save "error_upstream_${CODE}" "$CODE" "$TMP/body"   # keep it: a real failure fixture
          echo "ABORT: $name still failing (HTTP $CODE) after $attempt attempts. EIA may be down." >&2; exit 4
        fi
        echo "  $name: HTTP $CODE, retry $attempt/$((MAX_ATTEMPTS-1)) in ${delay}s" >&2
        sleep "$delay"; attempt=$((attempt+1)); delay=$((delay*2)) ;;
      *) echo "ABORT: unexpected HTTP $CODE on $name" >&2; exit 5 ;;
    esac
  done
}

DATA='data[]=capacity&data[]=outage&data[]=percentOutage'
SORT='sort[0][column]=period&sort[0][direction]=asc'

echo "Recording fixtures into $OUT"
# Failure fixture first: a deliberately invalid key (expected 403, saved as-is).
FIXTURE_KEY="invalid-key-for-fixture" call "us-nuclear-outages/data/?frequency=daily&${DATA}&length=1"
FIXTURE_KEY="invalid-key-for-fixture" save error_invalid_key "$CODE" "$TMP/body"

# Happy paths: a small page per route, plus a second page to exercise pagination.
fetch us_page1        "us-nuclear-outages/data/?frequency=daily&${DATA}&${SORT}&start=2024-01-01&end=2024-01-05&offset=0&length=3"
fetch us_page2        "us-nuclear-outages/data/?frequency=daily&${DATA}&${SORT}&start=2024-01-01&end=2024-01-05&offset=3&length=3"
fetch facility_page1  "facility-nuclear-outages/data/?frequency=daily&${DATA}&${SORT}&sort[1][column]=facility&sort[1][direction]=asc&start=2024-01-01&end=2024-01-01&offset=0&length=5"
fetch generator_page1 "generator-nuclear-outages/data/?frequency=daily&${DATA}&${SORT}&sort[1][column]=facility&sort[1][direction]=asc&sort[2][column]=generator&sort[2][direction]=asc&start=2024-01-01&end=2024-01-01&offset=0&length=5"
echo "Done. Review the files before committing (gitleaks also runs on commit)."
