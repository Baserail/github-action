#!/usr/bin/env bash
# Exercise preview.sh's environment target with stubbed curl and gh:
# no API calls, no secrets. The curl stub speaks the preview-
# environments API's real shapes (see preview_environments.go in the
# Baserail API repo): POST answers {environment, deployment, build,
# preview, created} — 201 the first time, 200 with a fresh build id
# after — and DELETE answers 204. The gh stub records calls and
# serves a PR comment list so create-then-update can be told apart.
# Flag files in $BASERAIL_TEST_STATE switch the stubs into failure
# modes or pre-existing state.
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

code=200; body=""
if [[ "$method" == "POST" && "$url" == *"/preview-environments" ]]; then
  if [[ -f "$state/api-422" ]]; then
    code=422
    body='{"detail":"connect the Baserail GitHub App to this team first (console Settings → GitHub)","status":422}'
  else
    pr_number=$(printf '%s' "$data" | jq -r '.prNumber // 7' 2>/dev/null || printf '7')
    count=0
    [[ -f "$state/build-count" ]] && count=$(cat "$state/build-count")
    count=$((count + 1)); printf '%s' "$count" >"$state/build-count"
    build_id=$(printf 'build-%04d' "$count")
    if [[ -f "$state/env-created" ]]; then
      code=200; created=false
    else
      code=201; created=true; : >"$state/env-created"
    fi
    body=$(jq -cn \
      --arg build "$build_id" \
      --argjson created "$created" \
      --argjson prNumber "$pr_number" \
      '{
         environment: {
           id: "env-22222222-2222-2222-2222-222222222222",
           projectId: "11111111-2222-3333-4444-555555555555",
           name: ("PR #" + ($prNumber | tostring)),
           slug: ("pr-" + ($prNumber | tostring)),
           deploymentCount: 1,
           createdAt: "2026-12-11T00:00:00Z",
           preview: {number: $prNumber, url: "https://github.com/owner/repo/pull/1", branch: "feat/test", status: "active"}
         },
         deployment: {
           id: "dep-22222222-2222-2222-2222-222222222222",
           projectId: "11111111-2222-3333-4444-555555555555",
           name: "Web App-feat-test",
           slug: "web-app-feat-test",
           region: "ng-abj-1",
           url: "https://web-app-feat-test.ng-abj-1.baserail.app",
           status: "provisioning"
         },
         build: {
           id: $build,
           projectId: "11111111-2222-3333-4444-555555555555",
           deploymentId: "dep-22222222-2222-2222-2222-222222222222",
           environmentId: "env-22222222-2222-2222-2222-222222222222",
           repoUrl: "https://github.com/owner/repo",
           ref: "feat/test",
           dockerfile: "Dockerfile",
           image: "",
           status: "queued",
           createdAt: "2026-12-11T00:00:00Z",
           updatedAt: "2026-12-11T00:00:00Z"
         },
         preview: {number: $prNumber, url: "https://github.com/owner/repo/pull/1", branch: "feat/test", status: "active"},
         created: $created
       }')
  fi
elif [[ "$method" == "DELETE" && "$url" == *"/preview-environments" ]]; then
  code=204; body=""
elif [[ "$method" == "GET" && "$url" == *"/projects" ]]; then
  body='{"projects":[{"id":"11111111-2222-3333-4444-555555555555","slug":"shop","name":"Shop"},{"id":"99999999-8888-7777-6666-555555555555","slug":"blog","name":"Blog"}]}'
else
  code=404; body='{"detail":"stub unexpected"}'
fi
if [[ -n "$outfile" ]]; then printf '%s' "$body" >"$outfile"; else printf '%s' "$body"; fi
[[ "$want_code" == "1" ]] && printf '%s' "$code"
exit 0
STUB

cat >"$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "${GH_LOG:?GH_LOG is required}"
state="${BASERAIL_TEST_STATE:?BASERAIL_TEST_STATE is required}"
# Listing a PR's comments: empty unless the marked comment pre-exists.
if [[ "$*" == *"comments?per_page=100"* ]]; then
  if [[ -f "$state/comment-exists" ]]; then
    printf '%s' '[{"id":99,"body":"<!-- baserail-preview -->\nold comment"}]'
  else
    printf '%s' '[]'
  fi
fi
exit 0
STUB
chmod +x "$TMP/bin/curl" "$TMP/bin/gh"

export PATH="$TMP/bin:$PATH"
export CURL_LOG="$TMP/calls.log"
export GH_LOG="$TMP/gh.log"
export BASERAIL_TEST_STATE="$TMP"
: >"$CURL_LOG"; : >"$GH_LOG"

expect_fail() {
  # expect_fail <logfile> <grep-pattern> -- <env assignments...>
  local log="$1" pattern="$2"; shift 3
  if env "$@" bash "$ROOT/preview.sh" >"$log" 2>&1; then
    echo "FAIL: expected preview.sh to fail ($pattern)" >&2; exit 1
  fi
  grep -q "$pattern" "$log"
}

BASE_ENV=(
  BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment
  BASERAIL_TEAM_SLUG=acme BASERAIL_PROJECT_ID=11111111-2222-3333-4444-555555555555
  BASERAIL_PR_NUMBER=7 BASERAIL_BRANCH=feat/test
  BASERAIL_COMMIT=abcdef123456789 BASERAIL_REPO=owner/repo
  BASERAIL_PR_URL=https://github.com/owner/repo/pull/7
)

# --- create on PR open: POST by repo, outputs, comment posted ---
OUT="$TMP/out.txt"; SUM="$TMP/summary.md"; : >"$OUT"; : >"$SUM"
env "${BASE_ENV[@]}" GITHUB_OUTPUT="$OUT" GITHUB_STEP_SUMMARY="$SUM" \
  bash "$ROOT/preview.sh" >"$TMP/create.log" 2>&1

grep -qx 'preview_key=pr-7' "$OUT"
grep -qx 'preview_url=https://web-app-feat-test.ng-abj-1.baserail.app' "$OUT"
grep -qx 'deployment_url=https://web-app-feat-test.ng-abj-1.baserail.app' "$OUT"
grep -qx 'environment_id=env-22222222-2222-2222-2222-222222222222' "$OUT"
grep -qx 'environment_slug=pr-7' "$OUT"
grep -qx 'deployment_id=dep-22222222-2222-2222-2222-222222222222' "$OUT"
grep -qx 'build_id=build-0001' "$OUT"
grep -q 'POST https://app.baserail.dev/api/v1/teams/acme/projects/11111111-2222-3333-4444-555555555555/preview-environments' "$CURL_LOG"
grep -q '"repoUrl":"https://github.com/owner/repo"' "$CURL_LOG"
grep -q '"prNumber":7' "$CURL_LOG"
grep -q '"branch":"feat/test"' "$CURL_LOG"
grep -q '"headSha":"abcdef123456789"' "$CURL_LOG"
if grep 'preview-environments' "$CURL_LOG" | grep -q '"deploymentId"'; then
  echo "FAIL: repo create must not send deploymentId" >&2; exit 1
fi
grep -q "preview environment pr-7 created:" "$TMP/create.log"
grep -q 'https://web-app-feat-test.ng-abj-1.baserail.app' "$SUM"
# The marked comment is posted (none existed): gh POST with the marker,
# the building line and the preview URL in the body.
grep -q 'gh api -X POST repos/owner/repo/issues/7/comments' "$GH_LOG"
grep -q '<!-- baserail-preview -->' "$GH_LOG"
grep -q 'Baserail preview environment created — building abcdef1' "$GH_LOG"
grep -q 'Preview: https://web-app-feat-test.ng-abj-1.baserail.app' "$GH_LOG"

# --- synchronize: same environment/deployment back, a new build, and
# the existing marked comment is patched in place ---
: >"$GH_LOG"; : >"$TMP/comment-exists"
env "${BASE_ENV[@]}" BASERAIL_COMMIT=def5678aaaaaaa GITHUB_OUTPUT="$OUT" \
  bash "$ROOT/preview.sh" >"$TMP/sync.log" 2>&1
grep -qx 'build_id=build-0002' "$OUT"
grep -qx 'environment_id=env-22222222-2222-2222-2222-222222222222' "$OUT"
grep -qx 'deployment_id=dep-22222222-2222-2222-2222-222222222222' "$OUT"
grep -q "already existed (reused)" "$TMP/sync.log"
grep -q 'gh api -X PATCH repos/owner/repo/issues/comments/99' "$GH_LOG"
if grep -q 'gh api -X POST' "$GH_LOG"; then
  echo "FAIL: synchronize must update the marked comment, not post a new one" >&2; exit 1
fi

# --- create by project slug: resolved through the projects list ---
: >"$CURL_LOG"
env BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment \
  BASERAIL_TEAM_SLUG=acme BASERAIL_PROJECT_SLUG=shop \
  BASERAIL_PR_NUMBER=9 BASERAIL_BRANCH=feat/nine BASERAIL_COMMIT=9999999bbbbbbb \
  BASERAIL_REPO=owner/repo BASERAIL_COMMENT_ON_PR=false \
  GITHUB_OUTPUT="$OUT" bash "$ROOT/preview.sh" >"$TMP/slug.log" 2>&1
grep -q 'GET https://app.baserail.dev/api/v1/teams/acme/projects ' "$CURL_LOG"
grep -q 'POST https://app.baserail.dev/api/v1/teams/acme/projects/11111111-2222-3333-4444-555555555555/preview-environments' "$CURL_LOG"

# --- create by deployment-id: exactly one source specifier ---
: >"$CURL_LOG"
env "${BASE_ENV[@]}" BASERAIL_DEPLOYMENT_ID=srcdep-33333333-3333-3333-3333-333333333333 \
  BASERAIL_COMMENT_ON_PR=false GITHUB_OUTPUT="$OUT" \
  bash "$ROOT/preview.sh" >"$TMP/bydep.log" 2>&1
grep -q '"deploymentId":"srcdep-33333333-3333-3333-3333-333333333333"' "$CURL_LOG"
if grep 'preview-environments' "$CURL_LOG" | grep -q '"repoUrl"'; then
  echo "FAIL: deployment-id create must not send repoUrl" >&2; exit 1
fi

# --- mode alias selects the environment target without target: ---
env BASERAIL_API_TOKEN=testtoken BASERAIL_MODE=preview-environment \
  BASERAIL_TEAM_SLUG=acme BASERAIL_PROJECT_ID=11111111-2222-3333-4444-555555555555 \
  BASERAIL_PR_NUMBER=7 BASERAIL_BRANCH=feat/test BASERAIL_COMMIT=abcdef123456789 \
  BASERAIL_REPO=owner/repo BASERAIL_COMMENT_ON_PR=false GITHUB_OUTPUT="$OUT" \
  bash "$ROOT/preview.sh" >"$TMP/alias.log" 2>&1
grep -q "preview environment pr-7" "$TMP/alias.log"

# --- comment-on-pr: false makes no gh calls at all ---
: >"$GH_LOG"
env "${BASE_ENV[@]}" BASERAIL_COMMENT_ON_PR=false GITHUB_OUTPUT="$OUT" \
  bash "$ROOT/preview.sh" >"$TMP/nocomment.log" 2>&1
if [[ -s "$GH_LOG" ]]; then
  echo "FAIL: comment-on-pr=false must not call gh" >&2; exit 1
fi

# --- delete on PR close, by PR number; again is still success ---
: >"$OUT"; : >"$CURL_LOG"
env BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment BASERAIL_MODE=delete \
  BASERAIL_TEAM_SLUG=acme BASERAIL_PROJECT_ID=11111111-2222-3333-4444-555555555555 \
  BASERAIL_PR_NUMBER=7 GITHUB_OUTPUT="$OUT" \
  bash "$ROOT/preview.sh" >"$TMP/delete.log" 2>&1
grep -q 'DELETE https://app.baserail.dev/api/v1/teams/acme/projects/11111111-2222-3333-4444-555555555555/preview-environments' "$CURL_LOG"
grep -q '"prNumber":7' "$CURL_LOG"
grep -qx 'preview_key=pr-7' "$OUT"
grep -q 'torn down (HTTP 204)' "$TMP/delete.log"
env BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment BASERAIL_MODE=delete \
  BASERAIL_TEAM_SLUG=acme BASERAIL_PROJECT_ID=11111111-2222-3333-4444-555555555555 \
  BASERAIL_PR_NUMBER=7 GITHUB_OUTPUT="$OUT" \
  bash "$ROOT/preview.sh" >"$TMP/delete2.log" 2>&1

# --- delete by preview deployment id when no PR number is in context ---
: >"$CURL_LOG"
env BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment BASERAIL_MODE=delete \
  BASERAIL_TEAM_SLUG=acme BASERAIL_PROJECT_ID=11111111-2222-3333-4444-555555555555 \
  BASERAIL_DEPLOYMENT_ID=dep-22222222-2222-2222-2222-222222222222 GITHUB_OUTPUT="$OUT" \
  bash "$ROOT/preview.sh" >"$TMP/delete-dep.log" 2>&1
grep -q '"deploymentId":"dep-22222222-2222-2222-2222-222222222222"' "$CURL_LOG"

# --- validation the API would otherwise answer 422/403 to ---
expect_fail "$TMP/noteam.log" "team-slug is required" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment \
  BASERAIL_PROJECT_ID=11111111-2222-3333-4444-555555555555 BASERAIL_PR_NUMBER=7
expect_fail "$TMP/noproject.log" "project-id or project-slug is required" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment \
  BASERAIL_TEAM_SLUG=acme BASERAIL_PR_NUMBER=7
expect_fail "$TMP/badslug.log" "not found in team" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment \
  BASERAIL_TEAM_SLUG=acme BASERAIL_PROJECT_SLUG=nope BASERAIL_PR_NUMBER=7
expect_fail "$TMP/nopr.log" "per pull request" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment \
  BASERAIL_TEAM_SLUG=acme BASERAIL_PROJECT_ID=11111111-2222-3333-4444-555555555555 \
  BASERAIL_BRANCH=feat/test
expect_fail "$TMP/badtarget.log" "target must be" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=banana BASERAIL_DATABASE_ID=db-1

# --- an API 422 (for example no claimed installation) fails the step
# with the API's own guidance in the log ---
: >"$TMP/api-422"
expect_fail "$TMP/api422.log" "connect the Baserail GitHub App" -- \
  BASERAIL_API_TOKEN=testtoken BASERAIL_TARGET=environment \
  BASERAIL_TEAM_SLUG=acme BASERAIL_PROJECT_ID=11111111-2222-3333-4444-555555555555 \
  BASERAIL_PR_NUMBER=7 BASERAIL_BRANCH=feat/test BASERAIL_REPO=owner/repo
rm -f "$TMP/api-422"

echo "preview-environment-test: PASS"
