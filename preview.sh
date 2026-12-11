#!/usr/bin/env bash
# Create or delete a Baserail preview database. Called by action.yml;
# configuration comes from BASERAIL_* environment variables (see action.yml).
# Requires: curl, jq (both preinstalled on GitHub-hosted runners).
set -euo pipefail

: "${BASERAIL_API_TOKEN:?BASERAIL_API_TOKEN is required (pass your Baserail API token)}"
: "${BASERAIL_DATABASE_ID:?BASERAIL_DATABASE_ID is required (source database id)}"

MODE="${BASERAIL_MODE:-create}"
API_BASE="${BASERAIL_API_BASE_URL:-https://app.baserail.dev}"
API_BASE="${API_BASE%/}"
EXPIRES_HOURS="${BASERAIL_EXPIRES_HOURS:-168}"
PLAN="${BASERAIL_PLAN:-dev}"
ALLOW_CALLER="${BASERAIL_ALLOW_CALLER:-true}"
FETCH_CREDENTIALS="${BASERAIL_FETCH_CREDENTIALS:-true}"
# Seconds to poll the credentials endpoint while a fresh preview provisions
# (it answers 409 until the copy is ready or asleep); a fresh copy takes a
# few minutes. BASERAIL_CREDENTIALS_POLL_SECONDS is an internal test knob.
CREDENTIALS_TIMEOUT="${BASERAIL_CREDENTIALS_TIMEOUT:-600}"
CREDENTIALS_POLL="${BASERAIL_CREDENTIALS_POLL_SECONDS:-10}"

# Preview key: pr-<number> on pull requests, preview-<short sha> otherwise.
# The API's rule: 1-20 chars, lowercase letters/digits/hyphens, starting and
# ending with a letter or digit.
KEY="${BASERAIL_PREVIEW_KEY:-}"
if [[ -z "$KEY" ]]; then
  if [[ -n "${BASERAIL_PR_NUMBER:-}" ]]; then
    KEY="pr-${BASERAIL_PR_NUMBER}"
  else
    KEY="preview-${BASERAIL_COMMIT:0:7}"
  fi
fi
if [[ ! "$KEY" =~ ^[a-z0-9]([a-z0-9-]{0,18}[a-z0-9])?$ ]]; then
  echo "error: preview key '$KEY' must be 1-20 chars of [a-z0-9-], starting and ending with a letter or digit" >&2
  exit 1
fi

# The API accepts expiresInHours 0 (meaning its 168h default) to 2160 (90d);
# require an explicit value in range so a typo fails here, not as a jq error.
if ! [[ "$EXPIRES_HOURS" =~ ^[0-9]+$ ]] || (( EXPIRES_HOURS < 1 || EXPIRES_HOURS > 2160 )); then
  echo "error: expires-hours must be a whole number between 1 and 2160 (90 days), got '$EXPIRES_HOURS'" >&2
  exit 1
fi
if ! [[ "$CREDENTIALS_TIMEOUT" =~ ^[0-9]+$ ]]; then
  echo "error: credentials-timeout-seconds must be a whole number of seconds, got '$CREDENTIALS_TIMEOUT'" >&2
  exit 1
fi

# Only write step outputs when running inside GitHub Actions.
out() {
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
  fi
}

# api METHOD path outfile -> prints HTTP status; body lands in outfile.
api() {
  local method="$1" path="$2" outfile="$3"
  shift 3
  curl -sS -o "$outfile" -w '%{http_code}' -X "$method" \
    -H "Authorization: Bearer $BASERAIL_API_TOKEN" \
    -H "Accept: application/json" "$@" "$API_BASE$path"
}

case "$MODE" in
  delete)
    code=$(api DELETE "/api/v1/databases/$BASERAIL_DATABASE_ID/previews/$KEY" /tmp/baserail-preview-response.json)
    if [[ "$code" == "404" ]]; then
      echo "Baserail preview '$KEY' already gone (404) — nothing to do."
    elif [[ "$code" =~ ^2 ]]; then
      echo "Deleted Baserail preview '$KEY' (HTTP $code)."
    else
      echo "error: delete preview failed (HTTP $code): $(cat /tmp/baserail-preview-response.json)" >&2
      exit 1
    fi
    out preview_key "$KEY"
    ;;
  create)
    allow_json=false
    [[ "$ALLOW_CALLER" == "true" ]] && allow_json=true
    pr_number="${BASERAIL_PR_NUMBER:-0}"
    [[ "$pr_number" =~ ^[0-9]+$ ]] || pr_number=0

    # Empty optional fields are omitted, not sent as "".
    body=$(jq -cn \
      --arg branch "${BASERAIL_BRANCH:-}" \
      --arg commit "${BASERAIL_COMMIT:-}" \
      --arg repo "${BASERAIL_REPO:-}" \
      --arg prUrl "${BASERAIL_PR_URL:-}" \
      --argjson prNumber "$pr_number" \
      --arg plan "$PLAN" \
      --argjson expiresInHours "$EXPIRES_HOURS" \
      --argjson allowCaller "$allow_json" \
      '{
         branch: $branch,
         commit: $commit,
         repo: $repo,
         prUrl: $prUrl,
         prNumber: (if $prNumber > 0 then $prNumber else null end),
         plan: $plan,
         expiresInHours: $expiresInHours,
         allowCaller: $allowCaller
       } | with_entries(select(.value != null and .value != ""))')

    resp=/tmp/baserail-preview-response.json
    code=$(api PUT "/api/v1/databases/$BASERAIL_DATABASE_ID/previews/$KEY" "$resp" \
      -H "Content-Type: application/json" -d "$body")
    if [[ ! "$code" =~ ^2 ]]; then
      echo "error: create preview failed (HTTP $code): $(cat "$resp")" >&2
      exit 1
    fi

    # The PUT response is the preview object: the database it made (or found)
    # nested under .database, plus .created (true only when this call made
    # it). Parse exactly that shape and fail loudly if it ever changes,
    # rather than exporting empty outputs.
    preview_id=$(jq -r '.database.id // empty' "$resp")
    if [[ -z "$preview_id" ]]; then
      echo "error: create preview response carried no database id (HTTP $code): $(cat "$resp")" >&2
      exit 1
    fi
    preview_name=$(jq -r '.database.name // empty' "$resp")
    preview_host=$(jq -r '.database.host // empty' "$resp")
    preview_port=$(jq -r '.database.port // empty' "$resp")
    preview_status=$(jq -r '.database.status // empty' "$resp")
    if [[ "$preview_status" == "failed" ]]; then
      echo "error: preview '$KEY' failed to start: $(jq -r '(.database.statusMessage // "") | if . == "" then "no detail given" else . end' "$resp")" >&2
      exit 1
    fi
    # (jq's // treats false as empty, so .created needs the null check.)
    case "$(jq -r '.created | if . == null then empty else tostring end' "$resp")" in
      true) created_word="created" ;;
      false) created_word="already existed" ;;
      *) created_word="upserted" ;;
    esac

    out preview_key "$KEY"
    out preview_id "$preview_id"
    out preview_name "$preview_name"
    out preview_host "$preview_host"
    out preview_port "$preview_port"
    echo "Baserail preview '$KEY' $created_word: id=$preview_id name=$preview_name host=$preview_host port=$preview_port status=${preview_status:-unknown}"

    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      {
        echo "### Baserail preview \`$KEY\`"
        echo "| | |"
        echo "| --- | --- |"
        echo "| Preview ID | \`$preview_id\` |"
        echo "| Name | \`$preview_name\` |"
        echo "| Host | \`$preview_host:$preview_port\` |"
        echo "| Expires | after $EXPIRES_HOURS hours without a create call |"
      } >>"$GITHUB_STEP_SUMMARY"
    fi

    # Connection string for the preview, if requested. Treated as a secret:
    # masked in logs and only exported via the database_url step output.
    # The create response carries no credentials, so fetch them through the
    # SOURCE database's preview-credentials endpoint (the one brctl uses):
    # a token scoped to the source database is authorised there, whereas
    # GET /databases/{preview-id}/credentials 403s for source-limited tokens
    # ("limited to particular databases"). The token also needs the data
    # scope for this endpoint.
    #
    # A freshly created preview is still provisioning at first and the API
    # answers 409 until it is ready (or asleep), so poll until
    # CREDENTIALS_TIMEOUT. If the connection string was asked for and never
    # arrives, fail the step: silently exporting an empty database-url
    # would send the job on to fail later, far from the cause. A 403 (the
    # token lacks the data scope, or cannot reach the source database)
    # will not heal by waiting, so stop polling at once — but still fail.
    if [[ "$FETCH_CREDENTIALS" == "true" ]]; then
      creds=/tmp/baserail-preview-credentials.json
      db_url=""; db_password=""; code=000
      deadline=$(( $(date +%s) + CREDENTIALS_TIMEOUT ))
      while true; do
        code=$(api GET "/api/v1/databases/$BASERAIL_DATABASE_ID/previews/$KEY/credentials" "$creds") || code=000
        if [[ "$code" =~ ^2 ]]; then
          db_url=$(jq -r '.uri // empty' "$creds")
          db_password=$(jq -r '.password // empty' "$creds")
          break
        fi
        if [[ "$code" == "403" ]] || (( $(date +%s) >= deadline )); then
          break
        fi
        sleep "$CREDENTIALS_POLL"
      done
      if [[ -z "$db_url" ]]; then
        if [[ "$code" == "403" ]]; then
          echo "error: could not fetch preview credentials (HTTP 403): $(cat "$creds") — the token needs the data scope and must be able to reach the source database" >&2
        else
          echo "error: preview '$KEY' was not ready after ${CREDENTIALS_TIMEOUT}s (last credentials response HTTP $code): $(cat "$creds") — re-run once it has finished provisioning" >&2
        fi
        exit 1
      fi
      echo "::add-mask::$db_url"
      [[ -n "$db_password" ]] && echo "::add-mask::$db_password"
      out database_url "$db_url"
    fi
    ;;
  *)
    echo "error: mode must be 'create' or 'delete', got '$MODE'" >&2
    exit 1
    ;;
esac
