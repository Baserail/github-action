#!/usr/bin/env bash
# Create or delete a Baserail pull-request preview. Called by action.yml;
# configuration comes from BASERAIL_* environment variables (see action.yml).
# Requires: curl, jq (both preinstalled on GitHub-hosted runners).
#
# Two targets (BASERAIL_TARGET):
#   database    (default) a preview copy of one database, below as before.
#   environment a full preview environment for the PR, via
#               POST/DELETE /api/v1/teams/{team}/projects/{project}/
#               preview-environments (preview_environments.go in the API
#               repo), which runs the same server-side core as the
#               GitHub App webhook path.
set -euo pipefail

: "${BASERAIL_API_TOKEN:?BASERAIL_API_TOKEN is required (pass your Baserail API token)}"

MODE="${BASERAIL_MODE:-create}"
TARGET="${BASERAIL_TARGET:-database}"
# Mode aliases: preview-environment[-delete] select the environment target.
case "$MODE" in
  preview-environment) MODE="create"; TARGET="environment" ;;
  preview-environment-delete) MODE="delete"; TARGET="environment" ;;
esac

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

case "$TARGET" in
  database)
    : "${BASERAIL_DATABASE_ID:?BASERAIL_DATABASE_ID is required (source database id)}"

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
    ;;

  environment)
    # --- resolve the project id (an explicit id wins; a slug is
    # resolved through the team's projects list, which any token with
    # the always-included view scope may read) ---
    TEAM_SLUG="${BASERAIL_TEAM_SLUG:-}"
    if [[ -z "$TEAM_SLUG" ]]; then
      echo "error: team-slug is required when target is environment" >&2
      exit 1
    fi
    if [[ ! "$TEAM_SLUG" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]]; then
      echo "error: team-slug '$TEAM_SLUG' must be a team slug (letters, digits, hyphens)" >&2
      exit 1
    fi
    resolve_project_id() {
      if [[ -n "${BASERAIL_PROJECT_ID:-}" ]]; then
        printf '%s' "$BASERAIL_PROJECT_ID"
        return 0
      fi
      if [[ -z "${BASERAIL_PROJECT_SLUG:-}" ]]; then
        echo "error: project-id or project-slug is required when target is environment" >&2
        return 1
      fi
      local projects=/tmp/baserail-projects-response.json
      local code
      code=$(api GET "/api/v1/teams/$TEAM_SLUG/projects" "$projects")
      if [[ ! "$code" =~ ^2 ]]; then
        echo "error: list projects failed (HTTP $code): $(cat "$projects") — check team-slug and the token" >&2
        return 1
      fi
      local id
      id=$(jq -r --arg slug "$BASERAIL_PROJECT_SLUG" '[.projects[]? | select(.slug == $slug) | .id] | first // empty' "$projects")
      if [[ -z "$id" ]]; then
        local available
        available=$(jq -r '[.projects[]?.slug] | join(", ")' "$projects")
        echo "error: project slug '${BASERAIL_PROJECT_SLUG}' not found in team '$TEAM_SLUG' (projects: ${available:-none}); pass project-id instead" >&2
        return 1
      fi
      printf '%s' "$id"
    }
    PROJECT_ID_RESOLVED=$(resolve_project_id)
    PREVIEW_ENVIRONMENTS_PATH="/api/v1/teams/$TEAM_SLUG/projects/$PROJECT_ID_RESOLVED/preview-environments"

    # Post or update the one marked Baserail PR comment via gh, the
    # same marker the App webhook uses, so the two paths share a
    # single comment. Best effort: the preview itself stands whether
    # or not the comment lands (like the webhook's).
    comment_on_pr() {
      local body="$1"
      if [[ "${BASERAIL_COMMENT_ON_PR:-true}" != "true" ]]; then
        return 0
      fi
      if ! command -v gh >/dev/null 2>&1; then
        echo "::warning::gh not found; skipping the PR comment"
        return 0
      fi
      if [[ -z "${BASERAIL_REPO:-}" || -z "${BASERAIL_PR_NUMBER:-}" ]]; then
        echo "::warning::no PR context; skipping the PR comment"
        return 0
      fi
      local comments existing_id
      if ! comments=$(gh api "repos/$BASERAIL_REPO/issues/$BASERAIL_PR_NUMBER/comments?per_page=100" 2>/dev/null); then
        echo "::warning::could not list PR comments via gh; skipping the PR comment"
        return 0
      fi
      existing_id=$(printf '%s' "$comments" | jq -r --arg marker '<!-- baserail-preview -->' '[.[]? | select((.body // "") | contains($marker)) | .id] | first // empty' 2>/dev/null || true)
      if [[ -n "$existing_id" ]]; then
        if ! gh api -X PATCH "repos/$BASERAIL_REPO/issues/comments/$existing_id" -f body="$body" >/dev/null 2>&1; then
          echo "::warning::could not update the Baserail PR comment"
        fi
      else
        if ! gh api -X POST "repos/$BASERAIL_REPO/issues/$BASERAIL_PR_NUMBER/comments" -f body="$body" >/dev/null 2>&1; then
          echo "::warning::could not post the Baserail PR comment"
        fi
      fi
      return 0
    }

    case "$MODE" in
      create)
        if ! [[ "${BASERAIL_PR_NUMBER:-}" =~ ^[0-9]+$ ]] || [[ "$((10#${BASERAIL_PR_NUMBER:-0}))" == "0" ]]; then
          echo "error: a preview environment is per pull request — no PR number in context (run on pull_request, or pass the branch/sha inputs of your event); got '${BASERAIL_PR_NUMBER:-}'" >&2
          exit 1
        fi
        if [[ -z "${BASERAIL_BRANCH:-}" ]]; then
          echo "error: branch is required for a preview environment (github.head_ref in a pull_request run)" >&2
          exit 1
        fi
        # The source: an explicit deployment-id, else this repo (the
        # server finds the deployment built from it in the project).
        # Exactly one is sent, as the API requires.
        repo_url=""
        if [[ -z "${BASERAIL_DEPLOYMENT_ID:-}" ]]; then
          if [[ -z "${BASERAIL_REPO:-}" ]]; then
            echo "error: pass deployment-id, or run where the repo is known (github.repository) so the source deployment can be found by repo" >&2
            exit 1
          fi
          repo_url="https://github.com/$BASERAIL_REPO"
        fi

        body=$(jq -cn \
          --arg deploymentId "${BASERAIL_DEPLOYMENT_ID:-}" \
          --arg repoUrl "$repo_url" \
          --arg branch "$BASERAIL_BRANCH" \
          --arg headSha "${BASERAIL_COMMIT:-}" \
          --arg prUrl "${BASERAIL_PR_URL:-}" \
          --argjson prNumber "$((10#$BASERAIL_PR_NUMBER))" \
          '{
             prNumber: $prNumber,
             branch: $branch,
             deploymentId: (if $deploymentId != "" then $deploymentId else null end),
             repoUrl: (if $deploymentId != "" then null else $repoUrl end),
             headSha: (if $headSha != "" then $headSha else null end),
             prUrl: (if $prUrl != "" then $prUrl else null end)
           } | with_entries(select(.value != null))')

        resp=/tmp/baserail-preview-environment-response.json
        code=$(api POST "$PREVIEW_ENVIRONMENTS_PATH" "$resp" \
          -H "Content-Type: application/json" -d "$body")
        if [[ ! "$code" =~ ^2 ]]; then
          echo "error: create preview environment failed (HTTP $code): $(cat "$resp")" >&2
          exit 1
        fi

        # The response is {environment, deployment, build, preview,
        # created}. Parse exactly that shape and fail loudly if it
        # ever changes, rather than exporting empty outputs.
        env_id=$(jq -r '.environment.id // empty' "$resp")
        dep_id=$(jq -r '.deployment.id // empty' "$resp")
        if [[ -z "$env_id" || -z "$dep_id" ]]; then
          echo "error: create preview environment response carried no environment/deployment id (HTTP $code): $(cat "$resp")" >&2
          exit 1
        fi
        env_slug=$(jq -r '.environment.slug // empty' "$resp")
        dep_slug=$(jq -r '.deployment.slug // empty' "$resp")
        dep_url=$(jq -r '.deployment.url // empty' "$resp")
        build_id=$(jq -r '.build.id // empty' "$resp")
        build_status=$(jq -r '.build.status // empty' "$resp")
        # (jq's // treats false as empty, so .created needs the null check.)
        case "$(jq -r '.created | if . == null then empty else tostring end' "$resp")" in
          true) created_word="created" ;;
          false) created_word="already existed (reused)" ;;
          *) created_word="upserted" ;;
        esac

        out preview_key "pr-$((10#$BASERAIL_PR_NUMBER))"
        out preview_url "$dep_url"
        out deployment_url "$dep_url"
        out environment_id "$env_id"
        out environment_slug "$env_slug"
        out deployment_id "$dep_id"
        out build_id "$build_id"
        echo "Baserail preview environment pr-$((10#$BASERAIL_PR_NUMBER)) $created_word: environment=$env_id ($env_slug) deployment=$dep_id build=$build_id url=${dep_url:-none yet}"

        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
          {
            echo "### Baserail preview environment (PR #$((10#$BASERAIL_PR_NUMBER)))"
            echo "| | |"
            echo "| --- | --- |"
            echo "| Environment | \`$env_slug\` (\`$env_id\`) |"
            echo "| Deployment | \`$dep_slug\` (\`$dep_id\`) |"
            if [[ -n "$dep_url" ]]; then
              echo "| Preview URL | $dep_url |"
            fi
            echo "| Build | \`$build_id\` (${build_status:-queued}) |"
          } >>"$GITHUB_STEP_SUMMARY"
        fi

        # The marked PR comment, in the webhook's words where they
        # carry over: the same marker, the building line, and the
        # provisioning notes when a piece soft-failed.
        short_sha="${BASERAIL_COMMIT:-}"
        comment_body="<!-- baserail-preview -->
Baserail preview environment created — building ${short_sha:0:7}… (this comment updates as it builds)"
        if [[ -n "$dep_url" ]]; then
          comment_body+="
Preview: $dep_url"
        fi
        prov_notes=$(jq -r '[.environment.provisionErrors[]? | (.step + ": " + .message)] | join("; ")' "$resp")
        if [[ -n "$prov_notes" ]]; then
          comment_body+="

Provisioning notes: $prov_notes"
        fi
        comment_on_pr "$comment_body"
        ;;
      delete)
        # Teardown by PR number from the pull_request context; the
        # preview deployment id is the fallback when there is none.
        if [[ "${BASERAIL_PR_NUMBER:-}" =~ ^[0-9]+$ ]] && [[ "$((10#${BASERAIL_PR_NUMBER:-0}))" != "0" ]]; then
          body=$(jq -cn --argjson prNumber "$((10#$BASERAIL_PR_NUMBER))" '{prNumber: $prNumber}')
          delete_what="PR #$((10#$BASERAIL_PR_NUMBER))"
          out preview_key "pr-$((10#$BASERAIL_PR_NUMBER))"
        elif [[ -n "${BASERAIL_DEPLOYMENT_ID:-}" ]]; then
          body=$(jq -cn --arg deploymentId "$BASERAIL_DEPLOYMENT_ID" '{deploymentId: $deploymentId}')
          delete_what="preview deployment $BASERAIL_DEPLOYMENT_ID"
        else
          echo "error: deleting a preview environment needs the PR number (from the pull_request context) or deployment-id (the preview deployment id from the create call)" >&2
          exit 1
        fi
        resp=/tmp/baserail-preview-environment-response.json
        code=$(api DELETE "$PREVIEW_ENVIRONMENTS_PATH" "$resp" \
          -H "Content-Type: application/json" -d "$body")
        if [[ "$code" =~ ^2 ]]; then
          echo "Baserail preview environment ($delete_what) torn down (HTTP $code); already gone is success too."
        else
          echo "error: delete preview environment failed (HTTP $code): $(cat "$resp")" >&2
          exit 1
        fi
        ;;
      *)
        echo "error: mode must be 'create' or 'delete', got '$MODE'" >&2
        exit 1
        ;;
    esac
    ;;

  *)
    echo "error: target must be 'database' or 'environment', got '$TARGET'" >&2
    exit 1
    ;;
esac
