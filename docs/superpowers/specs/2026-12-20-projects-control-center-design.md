# Projects Control Center: design

Date: 2026-12-20 · Status: approved by Omar for an initial build (2026-12-20)

## Intent

Omar builds several apps under B-Code (the B-Code site itself, Arena, Aisha Quran Academy, Eladham Store, ClinoraX, and future ones). Today each one is deployed differently: some through GitHub Actions on push, others by SSH-ing into the server and running `git pull` + `docker compose` by hand (as was done on 2026-12-20 for the domain move).

He wants two things:

1. **Every app builds and deploys by itself on push**, with no one logging into a server.
2. **One place in the B-Code admin dashboard** to follow all his B-Code projects and control their deploys. The model is the "Connections" page he uses at work (an Odoo.sh-style screen): environments on the left (Production / Staging / Development), the selected branch's card with actions, and tabs with commits grouped by push, each push marked with its deploy result.

The per-branch decision "does a push here deploy, and to where?" must be a **setting in the dashboard**, not something edited in workflow files.

## Decisions from Omar (2026-12-20)

- These are Omar's **side projects under B-Code**, separate from his day job (Odoo developer at Global Solutions). Later B-Code will also record payments per project. That is out of scope now.
- He wants **Merge and Rebuild from the dashboard**. He accepts that the control center can write code on GitHub (see the risk note under "GitHub access").
- Later (not in the initial build): **copy production data to staging**, **backups listed with restore**, and other server operations. The architecture must leave room for these.
- It lives on **its own subdomain**, linked to the B-Code dashboard. Name chosen by Claude: **`ops.bcodetech.com`**.

## Architecture (Claude's call, follows from the decisions)

A **separate service, `ops/`, in this repo**, with its own container and its own nginx host `ops.bcodetech.com`:

- It shares the B-Code Postgres database (the `projects` table and its own new tables) and **B-Code logins**: ops has its own login form that checks the same `users` table (bcrypt) and only lets `admin` users in. It issues its own cookie signed with a separate `OPS_JWT_SECRET`. The B-Code cookie is host-only on app.bcodetech.com, and a leaked `JWT_SECRET` must not open ops.
- **Only the ops service holds the GitHub credential and, later, server credentials.** The public B-Code site and CMS (`bcode-app`) never hold them, so a bug in the public site can't reach deploy or merge power.
- The B-Code admin's Projects page links to `ops.bcodetech.com/projects/:id`.
- Stack matches the rest of the repo: Express + `pg` server, React + Vite + Tailwind client, built into one container.

## Goals

- Push to an enabled branch → build → deploy to that branch's environment, automatically.
- Per project, per linked repo, per branch: an on/off "auto-deploy" switch and a target environment, edited in the dashboard.
- A project page modeled on the Connections screenshot: environment sidebar, branch card, tabs **Commits** (grouped by push, with deploy status), **Activity**, **Logs** (deploy logs).
- Actions from the dashboard: **Deploy now** (manual run of a branch's deploy), **Merge…** (branch → branch through GitHub, e.g. `stage` → `main`), **Open site**.
- A projects overview that shows, at a glance, which projects are active, quiet, or stalled, and what needs attention (failed deploy, site down, open PRs).
- Only B-Code projects. Omar links repos to projects by hand.

## Non-goals

- Global Solutions work repos (the `GlobalOdoo` organization, and personal repos that are work, like `GlobalSolutions`, `gs-kpi-dashboard`). They are never listed automatically and Omar won't link them.
- In the initial build: a **Shell** button or server terminal, **Backups/Restore**, and **prod → staging data copy**. These are planned next phases, and they will run through the ops service, never through the public site.
- A **Members** tab.
- Runtime application logs (what a running container prints). Only deploy/build logs from GitHub Actions. Could be added later with a read-only server agent.
- Creating new staging servers/sites. An environment can only be selected for a branch if its deploy target already exists (see "Environments").

## Anti-goals (would make this a failure even if it works)

- The **public B-Code site** gaining any deploy, code or server power. All of that stays inside the ops service, which only `admin` users can reach. (Omar accepted that a compromise of the ops service itself could push code and deploy it, since Merge needs code-write access.)
- Deploys silently not happening. If a push arrives and the deploy is not triggered (switch off, dashboard error), the push still shows in the dashboard with that reason.
- Breaking the apps that already auto-deploy (Eladham, ClinoraX) during the migration.

## Current state (facts found on 2026-12-20)

| App | Repo | Server | Deploy today | Branches with an environment |
|---|---|---|---|---|
| B-Code site | `OmarBaiomay/react-portfolio` | arena-vps `/opt/b-code` | manual git pull + compose | `main` → bcodetech.com |
| Arena | `OmarBaiomay/arena` | arena-vps `/opt/arena` | manual: `git pull` + `deploy/webhook/deploy.sh` (CI only tests) | `main` → arenause.com |
| Aisha Quran Academy | `OmarBaiomay/AishaQuranAcademy` + `AishaQuranAcademyFE`, `-BE`, `-DB` | arena-vps `/opt/aisha` | manual: `deploy/redeploy.sh`, `deploy/redeploy-staging.sh` | `main` → aishaquran.com, `stage` → stage.aishaquran.com (staging containers exist, `deploy/docker-compose.staging.yml`) |
| Eladham Store | `OmarBaiomay/eladham-store` | eladham-vps (`/opt/eladham`, user `deploy`) | Actions on push: build image to GHCR, `deploy.sh <env> <image>` over SSH | `main` → production, `staging` → staging |
| ClinoraX | `OmarBaiomay/ClinoraX` | arena-vps `/opt/clinorax-demo` | Actions on push to `main`, SSH as root | `main` → clinora-x.com |

- Aisha's FE/BE/DB are **not real submodules** (`.gitmodules` has no mapping). They are three separate clones inside `/opt/aisha`, each on `main` and pulled on its own. A push to any of the four repos changes what Aisha runs.
- The admin dashboard already has **Projects** (`projects` table: title, client, status, dates, budget) with milestones and tasks (`admin/src/pages/Projects.jsx`, `ProjectDetail.jsx`, `server/src/routes/projects.route.js`, migration `007_projects_pm.sql`). This feature extends those projects; it does not create a second "project" concept.
- Server: Express + `pg`, SQL migrations in `server/src/db/migrations` (next is `017_…`). Roles: `admin`, `editor` (`requireAdmin` allows both, `requireSuperAdmin` only `admin`).
- `gh` is authenticated as `OmarBaiomay` locally; the server has no GitHub credentials yet.

## Approaches considered

**Where deploys run.** Chosen: GitHub Actions does all build/deploy work and the dashboard only talks to the GitHub API. Rejected: the dashboard running `git pull`/`docker compose` itself. That needs Docker access on the VPS, which is root-equivalent, on the same VPS as other apps. That breaks the first anti-goal. Rejected for now: a read-only server agent for runtime logs (possible later).

**Who decides whether a push deploys.** Omar picked option 1:

1. **Dashboard decides (chosen).** GitHub sends a push webhook to the B-Code server. The server records the push, looks up the branch's setting, and if auto-deploy is on, starts the repo's deploy workflow through `workflow_dispatch`. Gives the push-grouped Commits/Activity history for free. Cost: if the B-Code site is down at push time, no auto-deploy (the push is replayed or deployed manually later; see "Missed pushes").
2. Setting stored in GitHub (repo variable read by the workflow). Works while the dashboard is down, but the dashboard doesn't see pushes by itself, so history is weaker. Not chosen.

## Design

### Flow

```
git push ──► GitHub ──(push webhook, HMAC-signed)──► POST /api/github/webhook  (B-Code server)
                                                          │ store push + commits
                                                          │ lookup branch setting
                                                          ├─ auto-deploy OFF / no env → mark push "not deployed (reason)"
                                                          └─ ON → GitHub API: dispatch deploy.yml {environment, ref, sha}
GitHub Actions deploy.yml ── build ── deploy over SSH ──► VPS
GitHub ──(workflow_run webhook)──► server updates the deploy status: queued / running / success / failed
```

### Per-repo deploy workflow (one-time work in each repo)

- Each linked repo gets a `deploy.yml` with **only** `workflow_dispatch` (inputs: `environment`, plus the `ref`/`sha` to deploy) and a CI job for tests/build. The deploy job must no longer trigger on `push` itself, or every push would deploy twice. For Eladham and ClinoraX this means converting the existing workflows. Keep their build/deploy steps as they are, and only change the trigger and environment selection.
- The deploy job uses a GitHub **Environment** per target (`production`, `staging`) that holds that target's secrets (host, SSH key, known_hosts, path).
- Server side, each app gets a deploy script (pattern: Eladham's `deploy.sh <env> <image>`). The SSH key used by Actions is restricted in `authorized_keys` with `command="…/deploy.sh"` (forced command) and no pty/port forwarding, so a leaked key can only run that app's deploy. Prefer a non-root `deploy` user as on eladham-vps. (Docker group membership is still powerful. The forced command is the real limit.)
- **Multi-repo apps (Aisha):** the deploy workflow lives in the main `AishaQuranAcademy` repo. Its deploy script brings the main repo and the FE/BE/DB clones to the requested heads for that environment, then runs the existing `redeploy(.sh|-staging.sh)`. FE/BE/DB are linked to the same project **with their own branch settings**. A push to any of them, when enabled, dispatches the main repo's deploy workflow for the mapped environment. So no push to a sub-repo goes unseen.
- Apps on arena-vps currently deployed by hand (B-Code, Arena, Aisha) get the same treatment, reusing their existing scripts (`deploy/webhook/deploy.sh` for Arena, `deploy/redeploy*.sh` for Aisha).
- **Hardening during migration (my call):** ClinoraX currently deploys with a **root** SSH key to arena-vps. Its migration also moves it to the restricted `deploy` user + forced command, and the root key is removed from GitHub and `authorized_keys`. Eladham already uses a `deploy` user. It only gets the forced-command restriction.
- **Branch → environment enforced in GitHub too (my call):** each GitHub Environment gets a deployment-branch rule matching the branch mapped to it, so even a stolen credential can't dispatch a random branch to production. When Omar changes a mapping in the dashboard, the server updates that rule through the API. For B-Code, the existing manual commands become the deploy script: `git fetch` + checkout of the sha, then `docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build`.
- Every deploy reports the sha it deployed, so the dashboard can show "live version" per environment.

### Environments

An environment is a deploy target that exists in the repo (a GitHub Environment + server-side script support): name, URL, server label. The dashboard reads the list of GitHub Environments per repo and only offers those in the branch setting. Defaults at launch:

- B-Code: production (`main`)
- Arena: production (`main`)
- Aisha: production (`main`), staging (`stage`)
- Eladham: production (`main`), staging (`staging`)
- ClinoraX: production (`main`)

One environment is fed by at most one branch at a time (the dashboard enforces this), so two branches never fight over one site.

### Data (new migration `017_project_repos_deploys.sql`)

- `project_repos`: project_id → `owner/name`, GitHub repo id, default branch, webhook id/status. A project can link several repos (Aisha: the main repo; its FE/BE/DB submodule repos can be linked for commit history without deploy settings).
- `repo_environments`: repo → name, url, server label (synced from GitHub Environments, URL editable).
- `branch_deploy_settings`: repo + branch → environment (nullable), `auto_deploy` boolean, updated_by, updated_at.
- `pushes`: repo, branch, pusher, before/after sha, received_at, forced flag, `deploy_decision` (dispatched / disabled / no_env / error + message).
- `push_commits`: push → sha, message, author, timestamp, url.
- `deploys`: repo, environment, sha, trigger (auto / manual / merge), triggered_by user, Actions run id + url, status, started/finished timestamps.
- `webhook_deliveries` (delivery id) to ignore GitHub retries/duplicates.

### GitHub access

- One credential stored on the server, never sent to the browser: a **GitHub App** installed on Omar's account (preferred: fine-grained permissions, its own webhook secret, can be installed only on chosen repos). A fine-grained personal token is the fallback. Permissions: contents read/write (merge), actions read/write (dispatch, logs), metadata, environments read, webhooks (if using repo webhooks instead of the App's). No access to `GlobalOdoo`.
- Webhook endpoint verifies `X-Hub-Signature-256` with the secret and rejects anything unsigned. It is the only unauthenticated route this feature adds.

### Dashboard UI

**Projects list (existing page, extended):** each project row/card shows linked repos, last push (time, who, message), production deploy status, site up/down (an HTTP check of each environment URL, cached a few minutes), open PR count, and an activity label: active (push in the last 7 days), quiet (7–30), stalled (30+ days, with an active/planned status). Stalled and failed items sort to the top.

**Project page (existing `ProjectDetail`, new "Code & Deploys" area modeled on the screenshot):**

- Header buttons: Project (existing details/client/budget/milestones/tasks), Tasks (count), GitHub, Settings.
- Left sidebar: Production / Staging / Development. Development lists other branches (from GitHub, most recently pushed first). Each Production/Staging entry shows the branch mapped to it.
- Branch card: branch name, environment badge, live URL + up/down, live sha vs. latest sha ("2 commits not deployed"), buttons **Deploy now**, **Merge…** (choose target branch; GitHub merge API; on conflict show GitHub's message and a link, no conflict resolution in the dashboard), **Open site**.
- Tabs: **Commits** (grouped by push: pusher, time, commits with short sha and message, and a deploy badge per push: Success / Failed / Running / Not deployed (reason)); **Activity** (timeline of pushes, deploys, merges, setting changes, with who did each); **Logs** (deploy runs list; open one to see its step logs fetched from GitHub Actions, plus a link to the run).
- **Settings tab** (per linked repo): the branch table (branch, environment, auto-deploy switch), link/unlink repos, webhook health (last delivery received).

**Permissions:** the whole ops service is `admin` only. Changing deploy settings, Deploy now, Merge, and linking repos are **`admin` only** (`requireSuperAdmin`), since `editor` is for content work.

### Missed pushes

If the B-Code server was down, GitHub's webhook delivery fails. On startup and every few minutes, the server compares each linked repo's recent branch heads with recorded pushes and backfills missing ones as "missed – not auto-deployed". These show a **Deploy now** button. Missed pushes are never auto-deployed late, so a stale push never overwrites a newer manual deploy.

### Notifications

Failed deploys create an entry in the dashboard's existing Notifications. Email or WhatsApp alerts are out of scope for now (n8n can do them later from the same events).

## Who does the setup (my call)

Claude, working in Omar's sessions with his existing SSH (`arena-vps`, `eladham-vps`) and `gh` access, does the server and GitHub setup: GitHub App, deploy user, forced-command keys, Environments and secrets, and webhooks. Every server-side step is done behind a backup, as during the 2026-12-20 domain move. The plan includes these steps explicitly, with a check after each one. It also writes them into `DEPLOY.md` as a runbook.

## Projects table (my call)

The B-Code apps are added as rows in the existing `projects` table when Omar links their repos (no seed migration). The table stays as it is. Client fields are simply left empty for internal products. The overview's "stalled" label only applies to projects with linked repos.

## Rollout order

1. B-Code repo first (lowest risk, and it hosts the feature): deploy workflow + restricted deploy key + webhook + data model + Settings tab + Commits tab.
2. Arena and Aisha (manual today).
3. Eladham and ClinoraX: switch their existing push-triggered deploys to dispatch only, one at a time. Confirm one dashboard-triggered deploy succeeds before removing the old trigger.
4. Overview page, Activity, Logs, Merge.

## Left to the builder

- Exact layout/styling (follow existing admin components: `FormUI`, `StatusBadge`, i18n in `admin/src/i18n/translations.js`, both Arabic and English).
- Polling vs. live updates for running deploys (polling every few seconds while a run is active is fine).
- Caching of GitHub API reads and rate-limit handling.
- Whether site up/down checks run in the server on a timer or on page load with a cache.
- Per-app deploy script details, as long as the forced-command restriction holds and the deployed sha is reported.
