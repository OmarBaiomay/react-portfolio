# B-Code Ops Control Center (initial build) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship `ops.bcodetech.com`, an admin-only control center: link GitHub repos to B-Code projects, see branches and push-grouped commits, set per-branch auto-deploy, receive push webhooks that dispatch deploys, run Deploy now and Merge. The B-Code repo itself is the first app that deploys through it.

**Architecture:** A new `ops/` service in this repo (Express API + React/Vite/Tailwind SPA, one container `bcode-ops`), sharing the B-Code Postgres. Only ops holds the GitHub token. GitHub Actions does the build/deploy work. Ops dispatches `deploy.yml` with a `deploy_id` input, and the run name carries that id, so `workflow_run` webhooks map back to the `deploys` row.

**Tech Stack:** Node 20 (ESM), Express 4, `pg`, `jsonwebtoken`, `bcryptjs`, `cookie-parser`. Tests with the built-in `node:test` + `node:assert` (no new test deps), HTTP tests via `app.listen(0)` + `fetch`. Client: React 18, react-router-dom 6, Vite, Tailwind 3, lucide-react (same as `admin/`).

**Spec:** `docs/superpowers/specs/2026-12-20-projects-control-center-design.md`

## Deferred from the spec (not in this initial build)

- Backfilling missed pushes when the server was down.
- The site up/down checks on the overview.
- Syncing GitHub Environment branch rules automatically when a mapping changes (set by hand for B-Code in Task 8).
- Arena, Aisha, Eladham and ClinoraX migrations.
- Backups, restore, and prod → staging data copy.

## Global Constraints

- The whole ops API (except `POST /api/auth/login`, `GET /api/health`, `POST /api/github/webhook`) requires a valid `ops_token` cookie for a user whose `role === 'admin'`.
- Cookie `ops_token`: httpOnly, `secure` in production, `sameSite: 'strict'`, 7-day expiry, signed with `OPS_JWT_SECRET` (never `JWT_SECRET`).
- The GitHub token (`GITHUB_TOKEN`, a fine-grained PAT for initial build) and `GITHUB_WEBHOOK_SECRET` exist only in the ops container env. They never go into `bcode-app` or any response body.
- Webhook requests without a valid `X-Hub-Signature-256` (HMAC-SHA256 over the raw body) are rejected with 401 before any DB write.
- One environment is fed by at most one branch per repo (DB unique constraint).
- Missed or late pushes are never auto-deployed late.
- Repos under the `GlobalOdoo` owner are refused when linking (400, "work repos are not allowed").
- UI copy in Arabic and English (simple `t()` dictionary in `ops/client/src/i18n.js`), RTL when Arabic.
- Container port 3003 on the host (`OPS_PORT`, default 3003), internal 3001.

## Review Focus

1. **The same GitHub delivery arrives twice (GitHub retries).** Expected: one push row, at most one dispatch. Test in Task 4.
2. **A push to a branch with no setting row, or a branch deleted (`deleted: true`, `after` all zeros).** Expected: the push is recorded as `no_env` or ignored for deletes, and no dispatch. Test in Task 4.
3. **The GitHub API fails during dispatch (500, bad token).** Expected: push saved with `deploy_decision='error'` and the message. The webhook still answers 200, so GitHub doesn't retry into a duplicate. Test in Task 4.
4. **Two branches mapped to the same environment.** Expected: PUT returns 409 with a clear message, and the old mapping stays. Test in Task 5.
5. **Merge with conflicts (GitHub 409) or nothing to merge (204).** Expected: 409 is passed through with GitHub's message, and 204 becomes `{merged:false, reason:'up_to_date'}`. Test in Task 5.

---

## File Structure

```
server/src/db/migrations/017_ops_control_center.sql   tables (main migrator runs it)
ops/server/package.json
ops/server/src/app.js            buildApp({ github, db }) → express app (no listen)
ops/server/src/index.js          env checks, buildApp with real deps, listen
ops/server/src/db.js             pg pool + query()
ops/server/src/auth.js           login/logout/me routes + requireOps middleware
ops/server/src/github.js         createGithub({ token, fetchImpl }) → API methods
ops/server/src/webhook.js        verifySignature(), handlePush(), handleWorkflowRun(), router
ops/server/src/deploys.js        decideDeploy(), dispatchDeploy()
ops/server/src/routes/projects.js  projects, repos, branches, settings, pushes, deploys, merge
ops/server/test/*.test.js        node:test suites (fake github + fake db, or test DB)
ops/client/…                     Vite SPA (login, projects list, project page)
Dockerfile.ops                   builds ops/client, runs ops/server
docker-compose.prod.yml          + service `ops`
deploy/nginx-ops.conf.example    ops.bcodetech.com
.github/workflows/deploy.yml     B-Code's dispatch-only deploy workflow
deploy/bcode-deploy.sh           server-side deploy script (forced command)
```

**Test DB:** tests that need SQL use `TEST_DATABASE_URL` (the local `docker compose` Postgres from root `npm run db:up`, database `bcode_ops_test`). `ops/server/test/helpers.js` drops/creates the schema by running migration `017` plus a minimal `users` and `projects` table copied from `001`/`003`/`007` (only the columns ops reads).

---

### Task 1: Database tables

**Files:**
- Create: `server/src/db/migrations/017_ops_control_center.sql`
- Create: `ops/server/test/helpers.js`, `ops/server/test/schema.test.js`

**Interfaces:**
- Produces tables:
  - `project_repos(id uuid pk, project_id uuid fk projects on delete cascade, owner text, name text, github_id bigint, default_branch text, webhook_id bigint null, deploy_workflow text not null default 'deploy.yml', deploy_repo_id uuid null references project_repos(id)`: for Aisha sub-repos this points at the repo whose workflow deploys them`, created_at, unique(owner,name))`
  - `repo_environments(id uuid pk, repo_id fk cascade, name text, url text default '', server_label text default '', unique(repo_id,name))`
  - `branch_deploy_settings(id uuid pk, repo_id fk cascade, branch text, environment text null, auto_deploy bool default false, updated_by uuid null, updated_at, unique(repo_id,branch))` + partial unique index `(repo_id, environment) where environment is not null`
  - `pushes(id uuid pk, repo_id fk cascade, branch, pusher, before_sha, after_sha, forced bool, received_at, source text check in ('webhook','backfill'), deploy_decision text check in ('dispatched','disabled','no_env','error','missed'), decision_message text default '')`
  - `push_commits(id uuid pk, push_id fk cascade, sha, message, author, committed_at timestamptz, url, sort_order int)`
  - `deploys(id uuid pk, repo_id fk cascade, environment, sha, ref, trigger text check in ('auto','manual','merge'), triggered_by uuid null, push_id uuid null, run_id bigint null, run_url text default '', status text check in ('queued','running','success','failed','cancelled') default 'queued', started_at, finished_at null)`
  - `ops_activity(id uuid pk, project_id fk cascade, repo_id null, kind text, actor text, summary text, created_at)`
  - `webhook_deliveries(delivery_id text pk, received_at)`
- Indexes: `pushes(repo_id, received_at desc)`, `deploys(repo_id, environment, started_at desc)`, `ops_activity(project_id, created_at desc)`.

- [ ] **Step 1: Write failing test** `schema.test.js`: after `resetDb()`, inserting two `branch_deploy_settings` rows with the same `(repo_id, environment='production')` rejects with pg code `23505`, and two rows with `environment=null` succeed.
- [ ] **Step 2: Run** `cd ops/server && TEST_DATABASE_URL=… node --test test/schema.test.js`. Expected: FAIL (migration file missing).
- [ ] **Step 3: Write the migration and `helpers.js`** (`resetDb()`, `pool`, `seedAdmin({email,password,role})` → user id, `seedProject(title)` → id).
- [ ] **Step 4: Run test.** Expected: PASS.
- [ ] **Step 5: Commit** `feat(ops): database tables for repos, pushes and deploys`.

### Task 2: Ops server skeleton and login

**Files:**
- Create: `ops/server/package.json` (`"type":"module"`, scripts `start`, `dev`, `test: node --test test/`), `src/app.js`, `src/index.js`, `src/db.js`, `src/auth.js`
- Test: `ops/server/test/auth.test.js`

**Interfaces:**
- Produces: `buildApp({ db, github, env }) → express.Application`. `db` is `{ query(text, params) }`, `env` is `{ OPS_JWT_SECRET, GITHUB_WEBHOOK_SECRET, NODE_ENV }`.
- Produces: `requireOps(req,res,next)`, which sets `req.user = { id, email, fullName, role }`.
- Routes: `POST /api/auth/login {email,password}` → 200 `{user}` + cookie / 401 for a bad password / 403 for non-admin; `POST /api/auth/logout`; `GET /api/auth/me`; `GET /api/health` → `{ok:true}`.
- `index.js` exits with an error if `DATABASE_URL`, `OPS_JWT_SECRET`, `GITHUB_TOKEN` or `GITHUB_WEBHOOK_SECRET` is missing. In production it serves `ops/client/dist` with an SPA fallback.

- [ ] **Step 1: Failing tests:** an admin logs in and gets a `Set-Cookie` with `ops_token` and `HttpOnly`. An `editor` gets 403. A wrong password gets 401. `GET /api/projects` without a cookie gets 401. A cookie signed with a different secret gets 401.
- [ ] **Step 2: Run** `npm test`. Expected: FAIL.
- [ ] **Step 3: Implement.** Mount `express.json()` for everything **except** `/api/github/webhook` (that route uses `express.raw({type:'application/json'})`). Passwords are checked with `bcryptjs.compare` against `users.password`.
- [ ] **Step 4: Run tests.** Expected: PASS.
- [ ] **Step 5: Commit** `feat(ops): server skeleton with admin-only login`.

### Task 3: GitHub client

**Files:**
- Create: `ops/server/src/github.js`
- Test: `ops/server/test/github.test.js` (fake `fetchImpl` records the request and returns canned JSON)

**Interfaces:**
- Produces `createGithub({ token, fetchImpl = fetch })` returning:
  - `getRepo(owner, name)` → `{ id, defaultBranch, private }`
  - `listBranches(owner, name)` → `[{ name, sha }]` (paginated, up to 300)
  - `listCommits(owner, name, { sha, perPage=30 })` → `[{ sha, message, author, date, url }]`
  - `listEnvironments(owner, name)` → `[{ name }]`
  - `createWebhook(owner, name, { url, secret })` → `{ id }` (events `push`, `workflow_run`, content_type json)
  - `deleteWebhook(owner, name, id)`
  - `dispatchWorkflow(owner, name, workflow, { ref, inputs })` → `void` (expects 204)
  - `merge(owner, name, { base, head, message })` → `{ merged:true, sha }` | `{ merged:false, reason:'up_to_date' }`. Throws `GithubError{status:409,message}` on conflict.
  - `getRunJobs(owner, name, runId)` → `[{ name, status, conclusion, steps:[{name,status,conclusion}], htmlUrl }]`
  - `listOpenPulls(owner, name)` → count
- Every request sends `Authorization: Bearer <token>`, `Accept: application/vnd.github+json` and `X-GitHub-Api-Version: 2022-11-28`. Non-2xx throws `GithubError { status, message }`, where the message comes from GitHub's JSON `message`.

- [ ] **Step 1: Failing tests:** `dispatchWorkflow` POSTs to `/repos/o/r/actions/workflows/deploy.yml/dispatches` with body `{ref:'main',inputs:{environment:'production',deploy_id:'x',sha:'abc'}}`. `merge` maps 201 → `merged:true`, 204 → `up_to_date`, and 409 → throws with status 409. A 401 response throws `GithubError` with status 401. The token never appears in an error message.
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run.** Expected: PASS.
- [ ] **Step 5: Commit** `feat(ops): GitHub API client`.

### Task 4: Webhook receiver and deploy decisions

**Files:**
- Create: `ops/server/src/webhook.js`, `ops/server/src/deploys.js`
- Modify: `ops/server/src/app.js` (mount `POST /api/github/webhook`)
- Test: `ops/server/test/webhook.test.js`, `ops/server/test/deploys.test.js`

**Interfaces:**
- `verifySignature(rawBody: Buffer, header: string, secret) → boolean` (timing-safe).
- `decideDeploy(setting | null) → { decision: 'dispatched'|'disabled'|'no_env', environment? }`: no row → `no_env`; `environment` null → `no_env`; `auto_deploy` false → `disabled`; otherwise `dispatched` with the environment.
- `dispatchDeploy({ db, github, repo, environment, ref, sha, trigger, userId, pushId }) → deploy row`: inserts a `deploys` row first (status `queued`), then calls `github.dispatchWorkflow(deployRepo.owner, deployRepo.name, deployRepo.deploy_workflow, { ref: <deploy repo's branch for that env>, inputs:{ environment, deploy_id: row.id, sha } })`, where `deployRepo` is `repo.deploy_repo_id`'s repo or the repo itself. On GitHub error it sets the row to `failed` and rethrows.
- Push handling: dedupe by `X-GitHub-Delivery` in `webhook_deliveries`. Ignore an unknown repo (200 `{ignored:'unknown repo'}`). Ignore `deleted:true` and tag refs. Store the push plus up to 50 commits. Decide, dispatch if needed, and store `deploy_decision` and `decision_message`. Write an `ops_activity` row. Always answer 200 once the signature is valid.
- `workflow_run` handling: find the deploy by parsing `deploy <uuid>` from `workflow_run.display_title`. Map `status`/`conclusion` to `running` / `success` / `failed` / `cancelled`. Set `run_id`, `run_url`, `finished_at`.

- [ ] **Step 1: Failing tests (`deploys.test.js`):** a table test of `decideDeploy` for the four cases.
- [ ] **Step 2: Failing tests (`webhook.test.js`, test DB + fake github):**
  - bad signature → 401, and no `pushes` rows;
  - valid push to `main` with setting `{production, auto_deploy:true}` → 1 push `dispatched`, 1 deploy `queued`, the fake github got 1 dispatch with `inputs.sha === after`;
  - **the same delivery id sent twice → still 1 push, 1 dispatch** (Review Focus 1);
  - push to a branch with no setting → push `no_env`, 0 dispatches; `deleted:true` → 0 pushes (Review Focus 2);
  - fake github dispatch throws 500 → response 200, push `error` with the message, deploy `failed` (Review Focus 3);
  - `workflow_run` completed/success with `display_title: 'deploy <id>'` → deploy `success` with `run_url` set.
- [ ] **Step 3: Run.** Expected: FAIL.
- [ ] **Step 4: Implement.**
- [ ] **Step 5: Run.** Expected: PASS.
- [ ] **Step 6: Commit** `feat(ops): push webhook records pushes and dispatches deploys`.

### Task 5: Projects, repos, settings, deploy-now and merge API

**Files:**
- Create: `ops/server/src/routes/projects.js`
- Modify: `ops/server/src/app.js`
- Test: `ops/server/test/projects.test.js`

**Interfaces (all `requireOps`, JSON):**
- `GET /api/projects` → `[{ id, title, status, clientName, repos:[{id, fullName}], lastPush:{branch,pusher,at,message}|null, production:{status, sha, at}|null, openPulls, activity:'active'|'quiet'|'stalled'|'none' }]`. Activity uses the last push: ≤7 days active, ≤30 quiet, older stalled, no repos none. Sort: stalled or failed first, then by last push desc.
- `POST /api/projects/:id/repos {fullName, deployRepoId?}` → validates `owner/name`, refuses the `GlobalOdoo` owner (400), calls `getRepo`, `createWebhook(url = OPS_PUBLIC_URL + '/api/github/webhook')`, syncs `listEnvironments` into `repo_environments`, inserts. Answers 409 if the repo is already linked.
- `DELETE /api/projects/:id/repos/:repoId` → deletes the webhook (ignores 404), then deletes the row.
- `GET /api/repos/:repoId/branches` → GitHub branches merged with settings: `[{ name, sha, environment, autoDeploy, liveSha }]`, where `liveSha` is the latest `success` deploy sha for that environment.
- `PUT /api/repos/:repoId/branches/:branch/setting {environment|null, autoDeploy}` → upsert. The environment must exist in `repo_environments`, otherwise 400. Unique violation → **409 "production is already fed by branch X"** (Review Focus 4). Writes `ops_activity`.
- `PATCH /api/repos/:repoId/environments/:name {url, serverLabel}`.
- `GET /api/repos/:repoId/pushes?branch=&before=` → 20 pushes with commits and their latest deploy.
- `GET /api/repos/:repoId/deploys` → last 30. `GET /api/deploys/:id/jobs` → `github.getRunJobs`.
- `POST /api/repos/:repoId/deploy {branch}` → the branch must have an environment, then `dispatchDeploy(trigger 'manual')` at the branch head sha → 202 `{deploy}`.
- `POST /api/repos/:repoId/merge {base, head}` → `github.merge`. 409 is passed through with `{message}`, 204 becomes `{merged:false, reason:'up_to_date'}` (Review Focus 5). Writes `ops_activity`. It doesn't deploy by itself: the resulting push webhook does.
- `GET /api/projects/:id/activity` → the last 50 `ops_activity` rows.

- [ ] **Step 1: Failing tests:** linking `GlobalOdoo/x` → 400. Linking `OmarBaiomay/react-portfolio` creates a webhook through the fake github and stores the environments. Setting production on `main`, then on `stage` → 409, and `main` keeps it. Merge with a fake 409 → 409 with GitHub's message. A fake 204 → `up_to_date`. Deploy on a branch without an environment → 400. `GET /api/projects` labels a project with a 40-day-old push `stalled`.
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run.** Expected: PASS.
- [ ] **Step 5: Commit** `feat(ops): projects, repo linking, branch settings, deploy and merge API`.

### Task 6: Ops client

**Files:**
- Create: `ops/client/` (`package.json`, `vite.config.js` with dev proxy `/api` → `http://localhost:3003`, `tailwind.config.js` and `index.css` copying the admin's color variables `--c-ink`, `--c-muted` and the primary color from `admin/src/index.css`, `src/main.jsx`, `src/App.jsx`, `src/api.js`, `src/i18n.js`, `src/pages/Login.jsx`, `src/pages/Projects.jsx`, `src/pages/ProjectPage.jsx`, `src/components/EnvSidebar.jsx`, `BranchCard.jsx`, `CommitsTab.jsx`, `ActivityTab.jsx`, `LogsTab.jsx`, `SettingsTab.jsx`, `LinkRepoDialog.jsx`, `MergeDialog.jsx`)

**Interfaces:** consumes only the Task 2 and Task 5 HTTP API.

Layout follows the screenshot in the spec:
- **Projects page:** a card per project, with the activity dot (green/yellow/red/grey), repos, last push line, production badge, and open PRs.
- **Project page:** header (title, client, buttons: B-Code project → `https://app.bcodetech.com/projects/:id`, GitHub, Settings). Left: `EnvSidebar` with Production / Staging / Development (other branches, most recent first, with counts). Main: `BranchCard` (branch, env badge, live URL, "N commits not deployed" when `liveSha ≠ sha`, buttons Deploy now / Merge… / Open site), then tabs Commits | Activity | Logs | Settings.
- **CommitsTab:** pushes grouped as in the screenshot. Push header: pusher · time, right-side badge (Success / Failed / Running / Not deployed + reason). Rows: short sha (link) + message. A "Load more" button uses `before`.
- **LogsTab:** deploys list. Clicking one shows its jobs and steps with status icons, plus a link to the GitHub run. It polls every 5 s while any deploy is `queued`/`running`.
- **SettingsTab:** per repo, a branch table with an environment select (only that repo's environments plus "—") and an auto-deploy switch. 409 shows the server message as a toast. Also environment URL fields, the link-repo form, and unlink.

- [ ] **Step 1:** Scaffold and `npm run build`. Expected: the build succeeds.
- [ ] **Step 2:** Run against the dev server (`ops/server` with `.env.local`, real `GITHUB_TOKEN`, local DB): log in, link `OmarBaiomay/react-portfolio`, and see branches and environments. Check it in the browser at `http://localhost:5175`.
- [ ] **Step 3: Commit** `feat(ops): control center UI`.

### Task 7: Packaging and going live on ops.bcodetech.com

**Files:**
- Create: `Dockerfile.ops` (stage 1 builds `ops/client`; stage 2 is `node:20-alpine` with `ops/server` prod deps, `CMD node src/index.js`, a healthcheck on `/api/health`)
- Modify: `docker-compose.prod.yml` (service `ops`, container `bcode-ops`, `ports: '${OPS_PORT:-3003}:3001'`, env `DATABASE_URL`, `OPS_JWT_SECRET`, `GITHUB_TOKEN`, `GITHUB_WEBHOOK_SECRET`, `OPS_PUBLIC_URL=https://ops.bcodetech.com`, `NODE_ENV=production`, `depends_on: postgres healthy` and `app` started, so migrations ran)
- Modify: `.env.production.example`, `DEPLOY.md` (an ops section)
- Create: `deploy/nginx-ops.conf.example`

- [ ] **Step 1:** `docker compose -f docker-compose.prod.yml build ops`. Expected: success.
- [ ] **Step 2 (server, after Omar adds DNS `A ops → 72.61.17.109` and creates the fine-grained PAT):** back up nginx and env. Add `OPS_JWT_SECRET` (random 48 bytes), `GITHUB_TOKEN`, and `GITHUB_WEBHOOK_SECRET` (random) to `/opt/b-code/.env.production`. Install the nginx site. Run `certbot --nginx -d ops.bcodetech.com`. Then `git pull` and `docker compose … up -d --build`.
- [ ] **Step 3: Verify** that `curl https://ops.bcodetech.com/api/health` returns `{"ok":true}`, and that `/api/projects` without a cookie returns 401.
- [ ] **Step 4: Commit** `feat(ops): container, compose service and nginx for ops.bcodetech.com`.

### Task 8: B-Code deploys through ops

**Files:**
- Create: `.github/workflows/deploy.yml`, `deploy/bcode-deploy.sh`
- Modify: `DEPLOY.md`

**Interfaces:**
- `deploy.yml`: only `on: workflow_dispatch` with inputs `environment` (string), `deploy_id` (string), `sha` (string). `run-name: deploy ${{ inputs.deploy_id }}`. One job `deploy` with `environment: ${{ inputs.environment }}`. It writes `secrets.DEPLOY_SSH_KEY` and `secrets.DEPLOY_KNOWN_HOSTS`, then runs `ssh root@${{ secrets.DEPLOY_HOST }} "${{ inputs.sha }}"`.
- `deploy/bcode-deploy.sh` is installed on the server at `/usr/local/bin/bcode-deploy`. It reads `SSH_ORIGINAL_COMMAND`, rejects anything that isn't `^[0-9a-f]{40}$`, then runs `cd /opt/b-code && git fetch origin && git checkout --detach <sha> && docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build app`, and prints the sha.
- `authorized_keys` line on arena-vps: `command="/usr/local/bin/bcode-deploy",restrict ssh-ed25519 AAAA… bcode-actions-deploy`.

- [ ] **Step 1:** Create the GitHub Environment `production` on `OmarBaiomay/react-portfolio`, with a deployment-branch rule `main` and the secrets `DEPLOY_HOST`, `DEPLOY_SSH_KEY` and `DEPLOY_KNOWN_HOSTS` (`gh api` / `gh secret set --env production`).
- [ ] **Step 2:** Install the script and the restricted key on the server. Verify that `ssh -i key root@vps "rm -rf /"` prints "invalid sha" and does nothing.
- [ ] **Step 3:** In ops, link `OmarBaiomay/react-portfolio` to the B-Code project and set `main` → production with auto-deploy on.
- [ ] **Step 4: End-to-end:** commit this task's files and push to `main`. Expected: the ops Commits tab shows the push as Running, then Success. `bcodetech.com` serves the new sha (`/opt/b-code` HEAD = pushed sha).
- [ ] **Step 5:** Turn auto-deploy off, push a docs-only commit. Expected: it shows "Not deployed: auto-deploy off". Then click Deploy now. Expected: Success.
