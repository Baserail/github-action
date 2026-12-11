#!/usr/bin/env bash
# Exercise preview.sh with a stubbed curl: no API calls, no secrets.
# The stub speaks the API's real shapes (see previews.go in the Baserail API
# repo): PUT answers the preview object with the database nested under
# .database (plus .created), credentials answer 409 while the preview
# provisions and then the connection details, DELETE answers 202 deleting.
# Flag files in $BASERAIL_TEST_STATE switch the stub into failure modes.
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
state="${BASERAIL_TEST_STATE:?BASERAIL_TEST_STATE is required}"
key="${url##*/previews/}"; key="${key%%/*}"

# The preview object PUT/GET/DELETE answer: database nested, .created on PUT.
preview_body() {
  local status="$1" created="$2"
  jq -cn --arg key "$key" --arg status "$status" --argjson created "$created" '
    {
      key: $key,
      sourceId: "11111111-2222-3333-4444-555555555555",
      database: {
        id: "22222222-2222-2222-2222-222222222222",
        name: ("shop-" + $key),
        teamSlug: "acme",
        plan: "dev",
        host: "db.baserail.dev",
        port: 6433,
        status: $status,
        statusMessage: (if $status == "failed" then "restore exploded" else "" end),
        sleepAfterMinutes: 30,
        expiresAt: "2026-12-18T00:00:00Z",
        preview: {sourceId: "11111111-2222-3333-4444-555555555555", key: $key}
      },
      prNumber: 7,
      repo: "owner/repo",
      branch: "feat/test",
      commit: "abcdef123456789",
      createdAt: "2026-12-11T00:00:00Z",
      updatedAt: "2026-12-11T00:00:00Z",
      created: $created
    }'
}

code=200; body=""
if [[ "$url" == *"/credentials" ]]; then
  count=0
  [[ -f "$state/creds-count" ]] && count=$(cat "$state/creds-count")
  count=$((count + 1)); printf '%s' "$count" >"$state/creds-count"
  if [[ -f "$state/creds-always-403" ]]; then
    code=403; body='{"detail":"this token can'\''t see connection details or export data: it doesn'\''t have the data scope"}'
  elif [[ -f "$state/creds-always-409" || "$count" -lt 2 ]]; then
    # Provisioning: the API answers 409 until the preview is ready/sleeping.
    code=409; body='{"detail":"the preview is provisioning; try again when it is ready"}'
  else
    body='{"host":"db.baserail.dev","port":6432,"database":"app","user":"app","password":"testpw","uri":"postgresql://app:testpw@db.baserail.dev:6432/app?sslmode=require","publicCertificate":false}'
  fi
elif [[ "$method" == "DELETE" ]]; then
  code=202; body=$(preview_body deleting false)
elif [[ "$method" == "PUT" && "$url" == *"/previews/"* ]]; then
  code=201
  if [[ -f "$state/preview-failed" ]]; then
    body=$(preview_body failed true)
  elif [[ -f "$state/preview-exists" ]]; then
    code=200; body=$(preview_body ready false)
  else
    : >"$state/preview-exists"; body=$(preview_body provisioning true)
  fi
elif [[ "$method" == "GET" && "$url" == *"/previews/"* ]]; then
  body=$(preview_body ready false)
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
export BASERAIL_TEST_STATE="$TMP"
export BASERAIL_CREDENTIALS_POLL_SECONDS=0
: >"$CURL_LOG"

expect_fail() {
  # expect_fail <logfile> <grep-pattern> -- <env assignments...>
  local log="$1" pattern="$2"; shift 3
  if env "$@" bash "$ROOT/preview.sh" >"$log" 2>&1; then
    echo "FAIL: expected preview.sh to fail ($pattern)" >&2; exit 1
  fi
  grep -q "$pattern" "$log"
}

# --- create on a PR (key pr-7, credentials 409 while provisioning, then 200) ---
OUT1="$TMP/out1.txt"; SUM="$TMP/summary.md"; : >"$OUT1"; : >"$SUM"
BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 \
  BASERAIL_PR_NUMBER=7 BASERAIL_BRANCH=feat/test \
  BASERAIL_COMMIT=abcdef123456789 BASERAIL_REPO=owner/repo \
  BASERAIL_EXPIRES_HOURS=72 \
  GITHUB_OUTPUT="$OUT1" GITHUB_STEP_SUMMARY="$SUM" \
  bash "$ROOT/preview.sh" >"$TMP/create.log" 2>&1

grep -qx 'preview_key=pr-7' "$OUT1"
grep -qx 'preview_id=22222222-2222-2222-2222-222222222222' "$OUT1"
grep -qx 'preview_name=shop-pr-7' "$OUT1"
grep -qx 'preview_host=db.baserail.dev' "$OUT1"
grep -qx 'preview_port=6433' "$OUT1"
grep -q 'database_url=postgresql://app:testpw@db.baserail.dev:6432/app?sslmode=require' "$OUT1"
grep -q 'PUT https://app.baserail.dev/api/v1/databases/db-123/previews/pr-7' "$CURL_LOG"
grep -q '"prNumber":7' "$CURL_LOG"
grep -q '"expiresInHours":72' "$CURL_LOG"
if grep -q 'prUrl' "$CURL_LOG"; then
  echo "FAIL: empty prUrl must be omitted from the request body" >&2; exit 1
fi
grep -q 'GET https://app.baserail.dev/api/v1/databases/db-123/previews/pr-7/credentials' "$CURL_LOG"
grep -q "::add-mask::postgresql://app:testpw@" "$TMP/create.log"
grep -q "preview 'pr-7' created:" "$TMP/create.log"
grep -q 'status=provisioning' "$TMP/create.log"
grep -q 'Baserail preview' "$SUM"
grep -q 'pr-7' "$SUM"

# --- synchronize: the same preview back, created=false ---
BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 \
  BASERAIL_PR_NUMBER=7 BASERAIL_BRANCH=feat/test \
  BASERAIL_COMMIT=abcdef123456789 BASERAIL_REPO=owner/repo \
  GITHUB_OUTPUT="$OUT1" \
  bash "$ROOT/preview.sh" >"$TMP/sync.log" 2>&1
grep -q "preview 'pr-7' already existed:" "$TMP/sync.log"

# --- delete on PR close (202 from the stub, like the real API) ---
BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 \
  BASERAIL_MODE=delete BASERAIL_PR_NUMBER=7 GITHUB_OUTPUT="$OUT1" \
  bash "$ROOT/preview.sh" >"$TMP/delete.log" 2>&1
grep -q "Deleted Baserail preview 'pr-7' (HTTP 202)" "$TMP/delete.log"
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

# --- validation the API would otherwise answer 422 to ---
expect_fail "$TMP/badkey.log" "starting and ending with a letter or digit" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 BASERAIL_PREVIEW_KEY=-bad-
expect_fail "$TMP/badexpires.log" "expires-hours must be a whole number between 1 and 2160" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 BASERAIL_PR_NUMBER=7 \
  BASERAIL_EXPIRES_HOURS=9999

# --- credentials that never arrive fail the step (403: no data scope) ---
: >"$TMP/creds-always-403"
expect_fail "$TMP/creds403.log" "needs the data scope" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 BASERAIL_PR_NUMBER=7
rm -f "$TMP/creds-always-403"

# --- credentials stuck at 409 fail the step once the timeout passes ---
: >"$TMP/creds-always-409"
expect_fail "$TMP/creds409.log" "was not ready after 0s" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 BASERAIL_PR_NUMBER=7 \
  BASERAIL_CREDENTIALS_TIMEOUT=0
rm -f "$TMP/creds-always-409"

# --- a preview that failed to provision fails the step with its message ---
: >"$TMP/preview-failed"
expect_fail "$TMP/failed.log" "failed to start: restore exploded" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_DATABASE_ID=db-123 BASERAIL_PR_NUMBER=7
rm -f "$TMP/preview-failed"

echo "preview-test: PASS"
