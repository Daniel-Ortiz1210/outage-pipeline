#!/usr/bin/env bash
# Records real EIA API responses as test fixtures (tests/fixtures/).
# The key is read from $EIA_API_KEY or prompted silently; it is never echoed,
# never written to disk, and scrubbed from the saved responses.
set -euo pipefail

OUT="$(cd "$(dirname "$0")/.." && pwd)/tests/fixtures"
BASE="https://api.eia.gov/v2/nuclear-outages"
mkdir -p "$OUT"

if [[ -z "${EIA_API_KEY:-}" ]]; then
  read -rsp "EIA API key: " EIA_API_KEY; echo
fi
export EIA_API_KEY

DATA='data[]=capacity&data[]=outage&data[]=percentOutage'

fetch() { # $1=name  $2=url-path-and-query (without api_key)
  local name="$1" query="$2" tmp
  tmp="$(mktemp)"
  # -g: don't glob the [] in EIA params. -w: keep status code for the fixture.
  local code
  code=$(curl -sg -m 60 -o "$tmp" -w '%{http_code}' "${BASE}/${query}&api_key=${EIA_API_KEY}")
  python3 -I - "$tmp" "$OUT/$name.json" "$code" <<'PY'
import json, os, sys
src, dst, code = sys.argv[1], sys.argv[2], int(sys.argv[3])
key = os.environ["EIA_API_KEY"]
raw = open(src, encoding="utf-8").read().replace(key, "REDACTED")
try:
    body = json.loads(raw)
except json.JSONDecodeError:
    body = {"_non_json_body": raw[:2000]}
json.dump({"status_code": code, "body": body}, open(dst, "w"), indent=1)
print(f"  {os.path.basename(dst):45s} HTTP {code}")
PY
  rm -f "$tmp"
}

echo "Recording fixtures into $OUT"
SORT='sort[0][column]=period&sort[0][direction]=asc'
# One small page per route (length=3) + a second page to exercise pagination.
fetch us_page1        "us-nuclear-outages/data/?frequency=daily&${DATA}&${SORT}&start=2024-01-01&end=2024-01-05&offset=0&length=3"
fetch us_page2        "us-nuclear-outages/data/?frequency=daily&${DATA}&${SORT}&start=2024-01-01&end=2024-01-05&offset=3&length=3"
fetch facility_page1  "facility-nuclear-outages/data/?frequency=daily&${DATA}&${SORT}&sort[1][column]=facility&sort[1][direction]=asc&start=2024-01-01&end=2024-01-01&offset=0&length=5"
fetch generator_page1 "generator-nuclear-outages/data/?frequency=daily&${DATA}&${SORT}&sort[1][column]=facility&sort[1][direction]=asc&sort[2][column]=generator&sort[2][direction]=asc&start=2024-01-01&end=2024-01-01&offset=0&length=5"
# Failure case: a deliberately invalid key.
EIA_API_KEY_REAL="$EIA_API_KEY"; EIA_API_KEY="invalid-key-for-fixture"
fetch error_invalid_key "us-nuclear-outages/data/?frequency=daily&${DATA}&length=1"
EIA_API_KEY="$EIA_API_KEY_REAL"
echo "Done. Review the files before committing (gitleaks also runs on commit)."
