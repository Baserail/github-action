# Baserail preview database (GitHub Action)

Creates — or deletes — a Baserail **preview copy** (branch) of a PostgreSQL
database for a pull request, so each PR gets its own throwaway database
seeded from the source database, expiring automatically.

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
  `preview-key` (lowercase letters/digits/hyphens, ≤20 chars).
- Each create pushes expiry back (`expires-hours`, default 168h) and,
  with `allow-caller: true`, allow-lists the runner's IP on the preview.
- With `fetch-credentials: true` (default) it then calls
  `GET /api/v1/databases/{preview-id}/credentials` (polling briefly
  while the preview provisions) and exposes the connection string as
  the **secret** `database-url` output (masked in logs). Pass it to
  later steps via `env:` only — never echo it into PR comments,
  artifacts or logs.
- `delete` calls `DELETE …/previews/{key}` (verified against the live
  API); an already-deleted preview (404) is treated as success.
- A summary table (preview id/name/host/port — no secrets) is written
  to the run summary.

## Inputs / outputs

See `action.yml`. In short: `api-token` + `database-id` required;
`mode`, `preview-key`, `expires-hours`, `plan`, `allow-caller`,
`fetch-credentials`, `api-base-url` optional. Outputs: `preview-key`,
`preview-id`, `preview-name`, `preview-host`, `preview-port`,
`database-url` (secret).

Use a least-privilege Baserail API token stored as a GitHub secret
(**Account → API tokens** in the Baserail console; never paste it into
code or chat). The token needs the **change** scope to create previews
and the **manage** scope to delete them (otherwise the API returns
`403 … doesn't have the change scope`). To also receive the preview's
`database-url` output, the token must be authorised for the preview
database itself (e.g. an every-database token): a token limited to the
source database can create/delete the preview, but fetching its
credentials returns `403 … this token is limited to particular
databases, and this isn't one of them`, leaving `database-url` empty
(the Action warns and polls briefly while a preview provisions).
Preview copies are real databases (billed per plan until they
expire/sleep) — keep `expires-hours` tight for PRs.

## Tests

`test/preview-test.sh` exercises create/delete/key-derivation locally
with a stubbed `curl` (no API calls, no secrets). CI runs it plus
`shellcheck` on every push/PR (`.github/workflows/ci.yml`).

## Live test

`.github/workflows/preview-live.yml` is a manual
(**Actions → preview-live-test → Run workflow**) dispatch that creates
(or deletes) a real preview using the `BASERAIL_API_TOKEN` secret and
`BASERAIL_DATABASE_ID` repository variable. It dispatches a 1-hour
preview by default and never prints the connection string.
