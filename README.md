# Baserail preview database (GitHub Action)

Creates — or deletes — a Baserail **preview database**: a copy (branch) of a
PostgreSQL database made for a pull request, so each PR gets its own
throwaway database seeded from the source, expiring automatically.

## Two kinds of pull request previews

Baserail has two different per-PR previews. They solve different problems,
and this Action provides only the first one:

| | **Preview database** (this Action) | **Preview environment** (GitHub App) |
|---|---|---|
| What you get | A copy of one database, and its connection string as a step output | An ephemeral environment with a deployment built from the PR head branch, at its own address (e.g. `shop-api.ng-abj-1.baserail.app`) |
| Who creates it | This Action, from your workflow, with your API token | The Baserail GitHub App, from its webhook — no workflow needed |
| Database included | The preview copy itself | The environment branches the production (or source environment's) database where there is one to branch, and attempts a bucket |
| PR comment | None (the run summary lists the preview; never its credentials) | Baserail comments as the preview is created and builds, with its address once it is up |
| Teardown | `mode: delete` on `closed`, or auto-expiry | Closing the PR tears down the deployment, environment, database and bucket the preview provisioned |
| Best when | CI runs migrations/tests against a copy of production data **inside Actions** | Reviewers need a **running app** per PR, built and deployed by Baserail |

Use a preview database when your workflow needs `DATABASE_URL` for tests.
Use a preview environment when you want a shareable deployed app per PR.
They are independent mechanisms: enabling both for the same PR buys two
database copies and two sets of machinery, so pick per repository (or per
purpose) rather than stacking them by default.

### Set up a preview environment (no Action needed)

1. In the Baserail console, open your team's **Settings → GitHub** and
   choose **Connect GitHub**: install the Baserail GitHub App on your GitHub
   account or organisation, then link that installation to the team.
2. Create a deployment built from the repo (**New deployment → Build from
   Git**). Private repos build through the linked installation; without a
   linked installation only public repos build.
3. Open a pull request in that repo. Baserail copies the production
   environment's variables (or the source deployment's environment's),
   branches its database, provisions a bucket, and builds the PR's head
   branch for a preview deployment cloned from your source deployment's
   settings. Pushes rebuild it; closing the PR tears it all down. Your
   source deployment is never touched.

### Why this Action does not create preview environments

It could approximate one through the public environments/builds API, but
not faithfully — and a half-built version would leak databases and silently
build the wrong thing. In short: there is no token-authenticated
*create-or-get* preview-environment endpoint; the builds API cannot clone
the source deployment's region or its secret env vars (reads mask them);
private-repo clones need the App's installation token anyway; and tearing
down a deployment, database or bucket through the API needs the `manage`
scope, which has no place in a per-repo CI secret. The GitHub App webhook
does all of this server-side, where the sealed secrets and the preview row
live. The full analysis — and the API endpoint that would unblock an Action
mode — is in [`docs/preview-environments.md`](docs/preview-environments.md).

## Usage: preview databases

```yaml
jobs:
  test:
    runs-on: ubuntu-latest
    env:
      DATABASE_URL: ${{ steps.preview.outputs.database-url }}
    steps:
      - uses: actions/checkout@v4

      - name: Create preview database
        id: preview
        uses: Baserail/github-action@v1
        with:
          api-token: ${{ secrets.BASERAIL_API_TOKEN }}
          database-id: ${{ vars.BASERAIL_DATABASE_ID }}   # source database UUID
          expires-hours: '72'

      - run: npm ci && npm test   # uses DATABASE_URL (the preview copy)
```

Delete the preview when the PR closes:

```yaml
  cleanup:
    if: github.event.action == 'closed'
    runs-on: ubuntu-latest
    steps:
      - uses: Baserail/github-action@v1
        with:
          api-token: ${{ secrets.BASERAIL_API_TOKEN }}
          database-id: ${{ vars.BASERAIL_DATABASE_ID }}
          mode: delete
```

Trigger both from one workflow on
`pull_request: [opened, synchronize, reopened, closed]`, branching on
`github.event.action`. Guard the create job to same-repo branches
(`github.event.pull_request.head.repo.full_name == github.repository`) —
secrets aren't available to fork PRs, and you don't want strangers
spinning up databases.

## How it works

- `create` calls `PUT /api/v1/databases/{database-id}/previews/{key}`
  (idempotent — safe on every push). The key defaults to `pr-<number>`
  on pull requests, `preview-<short sha>` otherwise; override with
  `preview-key` (the API's rule: 1–20 chars, lowercase letters, digits and
  hyphens, starting and ending with a letter or digit).
- Each create pushes expiry back (`expires-hours`, default 168h, up to
  2160h/90d) and, with `allow-caller: true`, allow-lists the runner's IP on
  the preview. New previews sleep after 30 idle minutes by default and
  never get a standby; a database may have at most 3 previews at a time.
- With `fetch-credentials: true` (default) it then calls
  `GET /api/v1/databases/{source-id}/previews/{key}/credentials` and
  exposes the connection string as the **secret** `database-url` output
  (masked in logs). A fresh copy takes a few minutes to provision and the
  API answers `409` meanwhile, so the Action polls — by default for up to
  `credentials-timeout-seconds` (600s). If the connection string was asked
  for and never arrives (still provisioning at the timeout, or `403`
  because the token lacks the `data` scope), the step **fails** rather
  than exporting an empty `database-url`. Pass it to later steps via
  `env:` only — never echo it into PR comments, artifacts or logs.
- `delete` calls `DELETE …/previews/{key}`; an already-deleted preview
  (404) is treated as success.
- A summary table (id/name/host/port/status — no secrets) is written to
  the run summary, and the log says whether the call created the preview
  or found it already there.

## Inputs / outputs

See `action.yml`. In short: `api-token` + `database-id` required;
`mode`, `preview-key`, `expires-hours`, `plan`, `allow-caller`,
`fetch-credentials`, `credentials-timeout-seconds`, `api-base-url`
optional. Outputs (create): `preview-key`, `preview-id`, `preview-name`,
`preview-host`, `preview-port`, `database-url` (secret; only set when
`fetch-credentials` fetched it). Delete sets only `preview-key`.

Use a least-privilege Baserail API token stored as a GitHub secret
(**Account → API tokens** in the Baserail console; never paste it into
code or chat), limited to the source database. The token needs the
**change** scope to create *and delete* previews (`view` is always
included) and the **data** scope to fetch the preview's `database-url`.
Credentials are fetched through the source database's
preview-credentials endpoint, so a source-limited token works for the
whole lifecycle — no `manage` scope needed anywhere. Preview copies are
real databases (billed per plan until they expire or sleep) — keep
`expires-hours` tight for PRs.

## Tests

`test/preview-test.sh` exercises create/delete/key-derivation locally
with a stubbed `curl` speaking the API's real response shapes (including
the 409-while-provisioning credentials dance) — no API calls, no secrets.
CI runs it plus `shellcheck` on every push/PR
(`.github/workflows/ci.yml`).

## Live test

`.github/workflows/preview-live.yml` is a manual
(**Actions → preview-live-test → Run workflow**) dispatch that creates
(or deletes) a real preview using the `BASERAIL_API_TOKEN` secret and
`BASERAIL_DATABASE_ID` repository variable. It dispatches a 1-hour
preview by default and never prints the connection string.
