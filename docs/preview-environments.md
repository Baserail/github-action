# Preview environments: why the GitHub App webhook, not this Action

Baserail has two per-PR preview mechanisms:

- **Preview databases** — what this Action creates: a copy of one database,
  via `PUT /api/v1/databases/{id}/previews/{key}`, with a token limited to
  the source database.
- **Preview environments** — a whole ephemeral environment per PR, created
  by the Baserail GitHub App webhook (`pull_request` opened / synchronize /
  reopened): variables copied from the production environment (else the
  source deployment's environment), that environment's database branched,
  a bucket attempted, and a preview deployment — cloned from the source
  deployment's settings — built from the PR head branch with an App
  installation token. One marked PR comment tracks the build; closing the
  PR tears down exactly what the preview provisioned.

This document records why the second mechanism is deliberately **not**
also offered as an Action mode, even though the public API exposes
environment-clone and build endpoints. Each blocker is verified against
the API's current handlers; together they mean an Action mode could only
ever be a half-built approximation.

## What the token API offers today

- `POST /api/v1/teams/{team}/projects/{projectId}/environments/{environmentId}/clone`
  — a new environment copying the source's *environment-scope* variables,
  optionally branching a database (`branchFromProduction` /
  `branchFromEnvironmentId`) and/or provisioning a bucket. Not
  create-or-get: a taken slug is a 409.
- `POST /api/v1/teams/{team}/projects/{projectId}/builds` — queues a build
  of a Git repo branch. With no `deploymentId` it first creates a
  deployment from a `deployment` spec (name, port, size, type, framework,
  health path, replicas, env) — imageless until the build lands. With a
  `deploymentId` it builds *that* deployment.
- `DELETE` on environments, deployments, databases and buckets.

## Why that does not add up to a preview environment

1. **No create-or-get, and nowhere to record the preview.** The webhook
   path is idempotent because it keeps a preview row keyed by
   (installation, repo, PR) and reuses its environment/deployment on every
   synchronize. The public endpoints have no equivalent: an Action is
   stateless between pushes, so it would have to guess "the environment I
   made for this PR" from a slug convention or scrape its own PR comment.
   Worse, without the preview row the rest of the server does not know the
   environment is a preview: the console's preview badge, the push
   handler's "skip preview deployments" rule (a PR-branch push would then
   double-build), and the build-finished PR comment (keyed by the preview
   row) all key off it.

2. **The source deployment cannot be cloned through the API.** The
   webhook clones region, port, replicas, size, granular CPU/memory,
   health path, type and framework, and copies the deployment-scope env
   rows *sealed bytes verbatim* on the server. Through the token API:
   the build-create deployment spec has no region field (a new deployment
   lands in the team's default region, not the source's), and env var
   reads mask secret values — so the Action cannot read the source
   deployment's secrets to pass them on, even in principle. (The
   by-image `createDeployment` endpoint also requires an image, so it
   cannot create the imageless deployment a first build needs.)

3. **Private repos need the App anyway.** A build clones unauthenticated
   unless the team has a linked GitHub App installation for the repo's
   owner, in which case the *server* stamps that installation on the
   build. So for a private repo the Action mode silently depends on the
   App being installed and linked — at which point the webhook path is
   already available and strictly more capable. The webhook preview build
   always stamps the event's installation.

4. **Teardown needs `manage`, and leaks without it.** Deleting a
   deployment, a database or a bucket requires the `manage` scope; this
   Action's whole token story is `change` + `data` limited to the source
   database. And `DELETE …/environments/{id}` refuses while deployments
   exist and does *not* delete the environment's linked database/bucket
   (they keep running, unlinked). The webhook teardown marks the preview's
   own deployment, database and bucket deleting server-side. An Action
   teardown would need an owner-grade token in every repo and several
   calls, and any miss leaks billed resources.

5. **A database-limited token cannot call these endpoints at all.**
   Team/project-scoped operations (environments, builds, deployments) are
   closed to tokens limited to specific databases; the Action mode would
   need a broad team token with the `change` scope and no database
   restriction, held as a secret on every PR (including, on
   `pull_request`, fork-adjacent risk the README already warns about).

None of these is a matter of adding a few inputs. Items 1, 2 and 4 are
server-side properties (idempotency state, sealed-secret copying,
scoped teardown) that a workflow step cannot reproduce from outside.

## What would unblock an Action mode

A token-authenticated counterpart to the preview-database endpoint, for
example `PUT /api/v1/teams/{team}/projects/{projectId}/preview-environments/{key}`
(create-or-get) and a matching `DELETE`, that server-side:

- finds the source deployment built from the caller's repo and clones its
  spec (region, resources, health, type/framework, deployment env rows)
  into a new deployment in the preview environment;
- copies vars from production (else the source environment), branches the
  database and attempts the bucket, soft-failing pieces as the webhook
  does;
- registers the preview row, so the console badge, push-skip and
  build comments work, and stamps the linked installation for the clone;
- requires only `change` (create/delete), like preview databases.

…plus the usual PR tags (number, repo, branch, head SHA). With that
endpoint the Action mode would be a thin wrapper like `preview.sh` is
today. Until it exists, the supported route for preview environments is
the GitHub App webhook described in the README — install the App, link
the installation to the team, and create a deployment built from the
repo; no workflow or token secret required.
