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

# Preview key: pr-<number> on pull requests, preview-<short sha> otherwise.
KEY="${BASERAIL_PREVIEW_KEY:-}"
if [[ -z "$KEY" ]]; then
  if [[ -n "${BASERAIL_PR_NUMBER:-}" ]]; then
    KEY="pr-${BASERAIL_PR_NUMBER}"
  else
    KEY="preview-${BASERAIL_COMMIT:0:7}"
  fi
fi
if [[ ! "$KEY" =~ ^[a-z0-9-]{1,20}$ ]]; then
  echo "error: preview key '$KEY' must be 1-20 chars of [a-z0-9-]" >&2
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

    # The PUT response shape has varied (flat preview vs nested database);
    # fall back to GETting the preview if no id is visible.
    preview_id=$(jq -r '.id // .preview.id // .database.id // .databaseId // .preview.databaseId // empty' "$resp")
    if [[ -z "$preview_id" ]]; then
      code=$(api GET "/api/v1/databases/$BASERAIL_DATABASE_ID/previews/$KEY" "$resp")
      [[ "$code" =~ ^2 ]] || { echo "error: get preview failed (HTTP $code): $(cat "$resp")" >&2; exit 1; }
      preview_id=$(jq -r '.id // .preview.id // .database.id // .databaseId // .preview.databaseId // empty' "$resp")
    fi
    field() { jq -r --arg k "$1" \
      '(.[$k] // .preview[$k] // .database[$k] // empty) | tostring' "$resp" | head -n1; }
    preview_name=$(field name)
    preview_host=$(field host)
    preview_port=$(field port)

    out preview_key "$KEY"
    out preview_id "$preview_id"
    out preview_name "$preview_name"
    out preview_host "$preview_host"
    out preview_port "$preview_port"
    echo "Baserail preview '$KEY' ready: id=$preview_id name=$preview_name host=$preview_host port=$preview_port"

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
    # The create response normally carries no credentials, so fetch them
    # through the SOURCE database's preview-credentials endpoint (the one
    # brctl uses): a token scoped to the source database is authorised
    # there, whereas GET /databases/{preview-id}/credentials 403s for
    # source-limited tokens ("limited to particular databases").
    # A freshly created preview is still provisioning at first, so poll
    # briefly. The token also needs the data scope for this endpoint.
    if [[ "$FETCH_CREDENTIALS" == "true" ]]; then
      db_url=$(jq -r '.uri // .database.uri // .credentials.uri // .database.credentials.uri // empty' "$resp")
      db_password=$(jq -r '.password // .database.password // .credentials.password // .database.credentials.password // empty' "$resp")
      if [[ -z "$db_url" ]]; then
        creds=/tmp/baserail-preview-credentials.json
        code=000
        attempts="${BASERAIL_CREDENTIALS_ATTEMPTS:-12}"
        for ((i = 1; i <= attempts; i++)); do
          code=$(api GET "/api/v1/databases/$BASERAIL_DATABASE_ID/previews/$KEY/credentials" "$creds")
          if [[ "$code" =~ ^2 ]]; then
            db_url=$(jq -r '.uri // empty' "$creds")
            db_password=$(jq -r '.password // empty' "$creds")
            break
          fi
          # 403 (token not authorised for this database) will not heal by
          # waiting; anything else may just be provisioning. Don't retry 403.
          if [[ "$code" == "403" || "$i" == "$attempts" ]]; then
            echo "warning: could not fetch preview credentials (HTTP $code): $(cat "$creds")" >&2
            break
          fi
          sleep 10
        done
      fi
      if [[ -n "$db_url" ]]; then
        echo "::add-mask::$db_url"
        [[ -n "$db_password" ]] && echo "::add-mask::$db_password"
        out database_url "$db_url"
      fi
    fi
    ;;
  *)
    echo "error: mode must be 'create' or 'delete', got '$MODE'" >&2
    exit 1
    ;;
esac
