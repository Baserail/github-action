# Baserail previews (GitHub Action)

Creates — or deletes — a Baserail preview for a pull request, in two
forms (`target:` input):

- **`target: database`** (default) — a **preview database**: a copy
  (branch) of one PostgreSQL database made for a pull request, so
  each PR gets its own throwaway database seeded from the source,
  expiring automatically, with its connection string as a step output.
- **`target: environment`** — a **preview environment**: an ephemeral
  environment for the PR with a deployment built from the PR head
  branch, at its own address, cloned from your source deployment
  (variables, branched database and bucket included). This runs the
  same server-side core as the GitHub App webhook path — idempotent
  create-or-get on every push, teardown when the PR closes — driven
  from your workflow with an API token instead.

## Two kinds of pull request previews

Baserail has two different per-PR previews. They solve different
problems:

| | **Preview database** (`target: database`) | **Preview environment** (`target: environment`, or the GitHub App) |
|---|---|---|
| What you get | A copy of one database, and its connection string as a step output | An ephemeral environment with a deployment built from the PR head branch, at its own address (e.g. `shop-api.ng-abj-1.baserail.app`) |
| Who creates it | This Action, from your workflow, with your API token | The Baserail GitHub App from its webhook, **or** this Action (`target: environment`) with a `change`-scoped API token — both call the same server core |
| Database included | The preview copy itself | The environment branches the production (or source environment's) database where there is one to branch, and attempts a bucket |
| PR comment | None (the run summary lists the preview; never its credentials) | One marked Baserail comment tracks the build, with the preview address once it is up — the App posts it as the app, the Action updates the same marked comment via `gh` |
| Teardown | `mode: delete` on `closed`, or auto-expiry | Closing the PR tears down the deployment, environment, database and bucket the preview provisioned |
| Best when | CI runs migrations/tests against a copy of production data **inside Actions** | Reviewers need a **running app** per PR, built and deployed by Baserail |

Use a preview database when your workflow needs `DATABASE_URL` for
tests. Use a preview environment when you want a shareable deployed
app per PR. They are independent mechanisms: enabling both for the
same PR buys two database copies and two sets of machinery, so pick
per repository (or per purpose) rather than stacking them by default.

**Prefer the GitHub App for preview environments when it is
installed and linked**: it needs no token secret in the repo and no
workflow, comments as the build finishes, and reacts to PRs
centrally. Use `target: environment` when webhook-driven previews
are not covering a repo — for example an organisation where the App
is approved for builds but PR preview webhooks are not yet in place,
or a workflow that needs the preview URL as a step output for later
jobs. (The Action still needs the team's linked GitHub App
installation, below — it replaces the webhook trigger, not the
connection.) Don't run both for the same PR on every push: they
share one preview, so the second call just queues another build of
the same head.

### Set up a preview environment (GitHub App, no Action needed)

1. In the Baserail console, open your team's **Settings → GitHub** and
   choose **Connect GitHub**: install the Baserail GitHub App on your
   GitHub account or organisation, then link that installation to the
   team.
2. Create a deployment built from the repo (**New deployment → Build from
   Git**). Private repos build through the linked installation; without a
   linked installation only public repos build.
3. Open a pull request in that repo. Baserail copies the production
   environment's variables (or the source deployment's environment's),
   branches its database, provisions a bucket, and builds the PR's head
   branch for a preview deployment cloned from your source deployment's
   settings. Pushes rebuild it; closing the PR tears it all down. Your
   source deployment is never touched.

### Set up a preview environment with this Action

1. **Connect GitHub to the team and link the installation** for the
   repo's owner, exactly as above (**Settings → GitHub**). The
   preview build clones with that installation's token, and the
   preview row is keyed by it, so without a linked installation the
   API answers 422 with this guidance rather than guessing. (This is
   also why the Action is not a way to preview a repo whose owner has
   no linked installation at all — see the deferred notes in
   [`docs/preview-environments.md`](docs/preview-environments.md).)
2. **Create a source deployment built from the repo** in the project
   (New deployment → Build from Git) — the preview deployment is
   cloned from it. The Action finds it by this repo server-side, or
   you can name it with `deployment-id`.
3. **Make an API token** (Account → API tokens) with the **`change`**
   scope (`view` is always included): no `data`, no `manage`, and
   **not limited to specific databases** — preview environments are
   team/project operations, and a database-limited token is refused
   with 403. The token's owner also needs a member (or owner) role in
   the team. Store it as a repo secret.
4. **Add the workflow** below. Guard it to same-repo branches
   (`github.event.pull_request.head.repo.full_name == github.repository`)
   — secrets aren't available to fork PRs, and you don't want strangers
   spinning up environments. The `pull-requests: write` permission is
   for the marked PR comment (`comment-on-pr: false` needs only read).

```yaml
on:
  pull_request:
    types: [opened, synchronize, reopened, closed]

permissions:
  contents: read
  pull-requests: write   # for the marked Baserail PR comment

jobs:
  preview:
    if: github.event.pull_request.head.repo.full_name == github.repository
    runs-on: ubuntu-latest
    steps:
      - name: Create or update the preview environment
        if: github.event.action != 'closed'
        id: preview
        uses: Baserail/github-action@main   # pin a release once one is cut (@v1 predates this mode)
        with:
          target: environment
          api-token: ${{ secrets.BASERAIL_API_TOKEN }}
          team-slug: acme
          project-id: ${{ vars.BASERAIL_PROJECT_ID }}  # or project-slug: shop

      - name: Use the preview address in later steps
        if: github.event.action != 'closed'
        env:
          PREVIEW_URL: ${{ steps.preview.outputs.preview-url }}
        run: echo "preview at $PREVIEW_URL"

      - name: Tear down the preview environment
        if: github.event.action == 'closed'
        uses: Baserail/github-action@main
        with:
          target: environment
          mode: delete
          api-token: ${{ secrets.BASERAIL_API_TOKEN }}
          team-slug: acme
          project-id: ${{ vars.BASERAIL_PROJECT_ID }}
```

Outputs on create: `preview-url` (and its alias `deployment-url`),
`environment-id`, `environment-slug`, `deployment-id` (the *preview*
deployment), `build-id`, `preview-key` (`pr-<number>`). Delete sets
only `preview-key`. `deployment-id` as an *input* names the source
deployment to clone; omit it to have the server find the deployment
built from this repo in the project.

The [`docs/preview-environments.md`](docs/preview-environments.md)
note has the full API contract, how the Action and App paths share
one core, and the current limits (no TTL sweep if a `closed`
workflow never runs, for example).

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

### Preview environments (`target: environment`)

- `create` calls
  `POST /api/v1/teams/{team}/projects/{projectId}/preview-environments`
  with `{deploymentId xor repoUrl, prNumber, branch, headSha, prUrl}`,
  taken from the `github` context (`repoUrl` is this repo when no
  `deployment-id` input is given; `project-slug` is resolved via the
  projects list first). It is create-or-get: the first call makes
  the preview (server-side, like the webhook: vars copied from
  production or the source environment, its database branched, a
  bucket attempted, the source deployment's spec — region, size,
  health, secrets sealed as stored — cloned into the preview
  deployment, and a build of the PR head queued with the team's
  linked installation). A later push reuses the same environment
  and deployment and queues a new build (`201` then `200`, with
  `created` in the response).
- With `comment-on-pr: true` (default) it then posts or updates the
  one Baserail PR comment — carrying the same
  `<!-- baserail-preview -->` marker as the App webhook, so the two
  paths share a single comment — via `gh api`, best effort: a failed
  comment warns but never fails the preview. The comment says the
  preview is building <short sha>, links the preview URL when the
  deployment has one, and lists any soft provisioning failures.
- `delete` calls the same path with `DELETE {prNumber}` (or
  `{deploymentId}` of the preview deployment when no PR number is in
  context); the API answers 204 whether or not a preview was there.
  Teardown removes only what the preview provisioned (its
  deployment, environment, database and bucket); the source
  deployment is never touched.
- A summary (environment, deployment, preview URL, build — no
  secrets) is written to the run summary.
- There is **no TTL sweep** for Action-created previews: if the
  `closed` run never happens (workflow changed, event missed), the
  preview stays until it is deleted from the console. Keep the
  teardown job unconditional on `closed` for same-repo PRs.

### Preview databases (`target: database`, the default)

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

See `action.yml`. In short:

- Both targets: `api-token`, `mode` (`create`/`delete`; the aliases
  `preview-environment` / `preview-environment-delete` also select
  the environment target), `api-base-url`.
- `target: database`: `database-id` required; `preview-key`,
  `expires-hours`, `plan`, `allow-caller`, `fetch-credentials`,
  `credentials-timeout-seconds` optional. Outputs (create):
  `preview-key`, `preview-id`, `preview-name`, `preview-host`,
  `preview-port`, `database-url` (secret; only set when
  `fetch-credentials` fetched it). Delete sets only `preview-key`.
- `target: environment`: `team-slug` plus `project-id` or
  `project-slug` required; `deployment-id`, `comment-on-pr`,
  `github-token` optional. Outputs (create): `preview-url`,
  `deployment-url` (alias), `environment-id`, `environment-slug`,
  `deployment-id` (the preview deployment), `build-id`,
  `preview-key`. Delete sets only `preview-key`.

Use a least-privilege Baserail API token stored as a GitHub secret
(**Account → API tokens** in the Baserail console; never paste it into
code or chat). For preview databases limit it to the source database:
the token needs the **change** scope to create *and delete* previews
(`view` is always included) and the **data** scope to fetch the
preview's `database-url`. Credentials are fetched through the source
database's preview-credentials endpoint, so a source-limited token
works for the whole lifecycle — no `manage` scope needed anywhere.
Preview copies are real databases (billed per plan until they expire
or sleep) — keep `expires-hours` tight for PRs.

For preview environments use the **`change` scope only** (plus the
always-included `view`), held by a team member/owner, **not**
database-limited and not limited to a single environment (a
project-limited token for the same project works). No `manage` and no
`data` are needed: creating and tearing down are `change`, and the
secrets are cloned server-side, never through the token.

## Tests

`test/preview-test.sh` exercises the preview-database create/delete/
key-derivation locally with a stubbed `curl` speaking the API's real
response shapes (including the 409-while-provisioning credentials
dance), and `test/preview-environment-test.sh` does the same for
preview environments with stubbed `curl` *and* `gh` (create, reuse
with a fresh build, the marked comment posted then patched in place,
project-slug resolution, delete by PR number and by deployment,
validation failures) — no API calls, no secrets. CI runs both plus
`shellcheck` on every push/PR (`.github/workflows/ci.yml`).

## Live test

`.github/workflows/preview-live.yml` is a manual
(**Actions → preview-live-test → Run workflow**) dispatch that creates
(or deletes) a real preview database using the `BASERAIL_API_TOKEN`
secret and `BASERAIL_DATABASE_ID` repository variable. It dispatches
a 1-hour preview by default and never prints the connection string.
