# Preview environments: the App webhook and this Action share one core

Baserail has two per-PR preview mechanisms:

- **Preview databases** — a copy of one database,
  via `PUT /api/v1/databases/{id}/previews/{key}`, with a token limited
  to the source database. This Action's default target.
- **Preview environments** — a whole ephemeral environment per PR:
  variables copied from the production environment (else the source
  deployment's environment), that environment's database branched,
  a bucket attempted, and a preview deployment — cloned from the
  source deployment's settings — built from the PR head branch with
  an App installation token. One marked PR comment tracks the build;
  closing the PR tears down exactly what the preview provisioned.
  This runs **either** when the Baserail GitHub App webhook fires
  (`pull_request` opened / synchronize / reopened / closed), **or**
  when a caller drives it over the token API — which is what this
  Action's `target: environment` does, for repos and organisations
  the webhook path does not cover (and for workflows that need the
  preview URL as a step output).

Both routes run the same server-side core (`ensurePreviewCore` /
`teardownPreviewRow` in the API), keyed by the same preview row
(installation, repo, PR), so a preview started by one route is
reused — and torn down — by the other, and the console badge,
push-skip rule and build comments behave identically.

## The token API contract

```
POST   /api/v1/teams/{team}/projects/{projectId}/preview-environments
DELETE /api/v1/teams/{team}/projects/{projectId}/preview-environments
```

Both need the **`change`** scope and are **not session-only** (an API
token may call them). A `view`-only token, a viewer-role caller, and
a token limited to specific databases are refused by the role gate
(403) before the handlers run; a token for another team gets the
usual 404. A token limited to one existing environment cannot create
a *new* environment and is refused too; a project-limited token for
the same project works.

**POST body** (`CreatePreviewEnvironmentIn`):

| field | required | notes |
|---|---|---|
| `deploymentId` | xor `repoUrl` | Source deployment to clone; must be in this project, built from a GitHub repo, not itself a preview, not being deleted (422/409 otherwise) |
| `repoUrl` | xor `deploymentId` | `https://github.com/owner/repo[.git]` (ssh spelling normalized); the source is the team's most recent non-preview deployment built from it **in this project** |
| `prNumber` | yes (≥1) | The pull request |
| `branch` | yes | PR head branch to build (validated like a build ref) |
| `headSha` | no | Recorded on the preview row |
| `prUrl` | no | https link; derived from repo + number when absent |

Exactly one of `deploymentId`/`repoUrl` must be given (422 for both
or neither). The **installation** is derived server-side: the team's
claimed, unsuspended installation for the repo's owner (the same
resolution a direct build uses). No such installation → **422 with
connect-GitHub guidance** (install the App on the repo's account and
link it to the team under Settings → GitHub). No source deployment
for the repo in this project → **422** telling the caller to create
one (New deployment → Build from Git). A live preview for the same
PR in a different project → **409** (one preview per installation /
repo / PR across projects).

**POST response** (`201` the first time, `200` on reuse):

```json
{
  "environment": { "id": "…", "slug": "pr-142", "preview": {"number": 142, "url": "…", "branch": "…", "status": "active"} },
  "deployment":  { "id": "…", "url": "https://….baserail.app", "…": "…" },
  "build":       { "id": "…", "status": "queued", "…": "…" },
  "preview":     { "number": 142, "url": "…", "branch": "…", "status": "active" },
  "created": true
}
```

The environment is the existing `Environment` shape (including
`provisionErrors` for soft-failed pieces and the `preview` field —
`GET …/environments{,/{id}}` carries the same field, so status
reads need no new endpoint), the deployment the existing
`Deployment` shape (its `url` may be empty for workers/internal-only
deployments or regions without an apps host), and the build the
existing `Build` shape. Every POST queues a build of the given head
— a re-post after a push is the synchronize path; a re-post with an
unchanged head still queues a (redundant) build.

**DELETE body**: `{prNumber}` xor `{deploymentId}` (here the
*preview* deployment). Answers **204** whether the preview existed
or not (a deploymentId naming another project's preview is "none
here", also 204); neither/both identifiers is a 422. Teardown is the
webhook's: mark closed, flip the preview's own deployment/database/
bucket to deleting for their reconcilers, delete its environment
(and env vars) and the preview row, audit. The source deployment
and its pieces are never touched. Deleting takes `change`, not
`manage` — it only ever deletes what the preview itself provisioned.

## Why this had to be server-side (the old blockers, resolved)

An earlier version of this document explained why the Action *could
not* offer preview environments through the then-public API
(environment clone + builds). Each blocker is now addressed by the
endpoint above, which is exactly the webhook core exposed to
tokens:

1. **No create-or-get / no preview record** — the endpoint is
   create-or-get keyed by the preview row, so every synchronize
   reuses the one environment/deployment, and the console badge,
   push handler's preview-skip and build-finished comments all key
   off the same row.
2. **Source deployment unclonable client-side** — regions,
   granular resources and sealed deployment-scope env rows are
   cloned on the server from the stored source row; reads masking
   secrets no longer matters because no secret crosses the API.
3. **Private-repo clones need the App** — still true, and now
   explicit: the build is stamped with the team's claimed
   installation for the repo owner (422 when there is none), so the
   worker mints an installation token for the clone. The Action
   replaces the webhook *trigger*, not the GitHub connection.
4. **Teardown needing `manage`** — the endpoint performs the scoped
   teardown server-side under `change`, deleting only the preview's
   own pieces in one motion; nothing is left unlinked to leak.
5. **Database-limited tokens closed out** — by design, still: this
   is a team/project operation, so the token must be a team (or
   same-project) token with `change`. The elevated secret footprint
   vs a database-limited token is the honest cost, and is why the
   App path remains the recommendation when it is available.

## Choosing: App webhook vs the Action

- **App installed and linked, webhook covering the repo → use the
  App.** No secret in the repo, no workflow to maintain, the
  build-finished comment updates server-side, and PRs from any
  trigger shape (including ones no workflow runs on) get previews.
- **Webhook not covering the repo** (App approved for builds but PR
  events not yet wired for the org/repo, previews wanted only from
  CI contexts, or the workflow needs `preview-url` as an output for
  later jobs) → **`target: environment` in this Action**, with a
  `change`-only secret token and a `closed` teardown job.
- Don't trigger both on the same push: they share the preview, so
  the second call queues a duplicate build of the same head (the
  comment stays single, thanks to the shared marker).

## Current limits / deferred

- **A linked GitHub App installation is required even for public
  repos** (the preview row is keyed by installation, and the API
  answers 422 without one). Previews for public repos with no
  installation linked — a hypothetical fully App-free path keyed by
  installation 0 — are not implemented.
- **No TTL/expiry sweep for previews**: a preview lives until its
  PR's teardown runs. If a `closed` teardown never fires (workflow
  disabled or changed, run cancelled), the preview environment,
  deployment, database and bucket remain until deleted in the
  console. (Preview *databases* do expire; preview environments
  currently do not.)
- **Auto-discovery of the project by repo is not done**: the caller
  names the project (id or slug). A repo whose source deployment
  lives in a different project than the one named is a 422/409, not
  a silent cross-project create.
- The DELETE identifies the preview by PR number within the named
  project (the Action sends the context PR number on `closed`); if
  a project ever held previews for the same PR number from two
  repos, the most recently updated is the one torn down first.
