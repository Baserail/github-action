#!/usr/bin/env bash
# Exercise preview.sh with a stubbed curl: no API calls, no secrets.
# Asserts create (PUT + credentials), delete, and non-PR key derivation.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

cat >"$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
method="GET"; outfile=""; data=""; url=""; want_code=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -X) method="$2"; shift 2;;
    -o) outfile="$2"; shift 2;;
    -w) want_code=1; shift 2;;
    -H) shift 2;;
    -d) data="$2"; shift 2;;
    -*) shift;;
    *) url="$1"; shift;;
  esac
done
printf '%s %s DATA %s\n' "$method" "$url" "$data" >> "${CURL_LOG:?CURL_LOG is required}"
code=200; body=""
if [[ "$url" == *"/credentials" ]]; then
  body='{"uri":"postgresql://app:testpw@db.baserail.dev:6432/app?sslmode=require","password":"testpw","host":"db.baserail.dev","port":6432,"user":"app","database":"app"}'
elif [[ "$method" == "DELETE" ]]; then
  code=204; body=""
elif [[ "$url" == *"/previews/"* ]]; then
  body='{"id":"22222222-2222-2222-2222-222222222222","name":"xxx-pr-7","host":"db.baserail.dev","port":6433}'
else
  code=404; body='{"error":"stub unexpected"}'
fi
if [[ -n "$outfile" ]]; then printf '%s' "$body" >"$outfile"; else printf '%s' "$body"; fi
[[ "$want_code" == "1" ]] && printf '%s' "$code"
exit 0
STUB
chmod +x "$TMP/bin/curl"

export PATH="$TMP/bin:$PATH"
export CURL_LOG="$TMP/calls.log"
: >"$CURL_LOG"

# --- create on a PR (key pr-7, credentials fetched) ---
OUT1="$TMP/out1.txt"; SUM="$TMP/summary.md"; : >"$OUT1"; : >"$SUM"
BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 \
  BASERAIL_PR_NUMBER=7 BASERAIL_BRANCH=feat/test \
  BASERAIL_COMMIT=abcdef123456789 BASERAIL_REPO=owner/repo \
  BASERAIL_EXPIRES_HOURS=72 \
  GITHUB_OUTPUT="$OUT1" GITHUB_STEP_SUMMARY="$SUM" \
  bash "$ROOT/preview.sh" >"$TMP/create.log" 2>&1

grep -qx 'preview_key=pr-7' "$OUT1"
grep -qx 'preview_id=22222222-2222-2222-2222-222222222222' "$OUT1"
grep -q 'database_url=postgresql://app:testpw@db.baserail.dev:6432/app?sslmode=require' "$OUT1"
grep -q 'PUT https://app.baserail.dev/api/v1/databases/db-123/previews/pr-7' "$CURL_LOG"
grep -q '"prNumber":7' "$CURL_LOG"
grep -q '"expiresInHours":72' "$CURL_LOG"
if grep -q 'prUrl' "$CURL_LOG"; then
  echo "FAIL: empty prUrl must be omitted from the request body" >&2; exit 1
fi
grep -q 'GET https://app.baserail.dev/api/v1/databases/22222222-2222-2222-2222-222222222222/credentials' "$CURL_LOG"
grep -q '::add-mask::postgresql://app:testpw@' "$TMP/create.log"
grep -q 'Baserail preview' "$SUM"
grep -q 'pr-7' "$SUM"

# --- delete on PR close (204 from stub) ---
BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 \
  BASERAIL_MODE=delete BASERAIL_PR_NUMBER=7 GITHUB_OUTPUT="$OUT1" \
  bash "$ROOT/preview.sh" >"$TMP/delete.log" 2>&1
grep -q "Deleted Baserail preview 'pr-7' (HTTP 204)" "$TMP/delete.log"
grep -q 'DELETE https://app.baserail.dev/api/v1/databases/db-123/previews/pr-7' "$CURL_LOG"

# --- non-PR key derivation (preview-<short sha>, empty fields omitted) ---
OUT2="$TMP/out2.txt"; : >"$OUT2"
BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 \
  BASERAIL_COMMIT=deadbeefcafe GITHUB_OUTPUT="$OUT2" \
  bash "$ROOT/preview.sh" >"$TMP/nonpr.log" 2>&1
grep -qx 'preview_key=preview-deadbee' "$OUT2"
grep -q 'PUT https://app.baserail.dev/api/v1/databases/db-123/previews/preview-deadbee' "$CURL_LOG"
if grep 'previews/preview-deadbee' "$CURL_LOG" | grep -q '"branch"'; then
  echo "FAIL: empty branch must be omitted from the request body" >&2; exit 1
fi

echo "preview-test: PASS"
