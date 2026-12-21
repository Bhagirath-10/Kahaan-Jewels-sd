# Kahaan Jewels — server automation

Auto-deploy, daily log reports and uptime checks for the Kahaan Jewels
development and live servers, run by GitHub Actions.

**This repository is public.** It holds only scripts. Server addresses, users,
SSH keys and folder paths live in GitHub **secrets/variables**, which are never
shown in logs. The log report prints only counts, page patterns and error
types — never IP addresses, e-mails, user names or raw log lines.

| Workflow | When | What it does |
|---|---|---|
| **Deploy** | dev: every 10 min (when `AUTO_DEPLOY` = `true`) and on demand · live: by hand only | Each server pulls its branch from the private code repository. If there is a new commit: database backup (live, when the release has database changes) → update code → install packages if `req.txt` changed → system check → database update (`migrate`) → reload the PM2 apps → health check. If the site does not come back healthy, it returns to the previous version automatically. |
| **Server logs report** | daily 07:00 IST and on demand | Requests, 5xx/4xx counts, pages with errors, most common 404s, slowest pages, error types, PM2 status/restarts, disk, memory, last deploy. Full detail stays on the server in `~/kj-reports/`. |
| **Uptime check** | every 15 min | Opens the public sites; a failure e-mails the repository owner. |
| **Live server snapshot** | by hand only (`SNAPSHOT LIVE`) | One-time code + database backup and saves code that exists only on the server to a branch. Does not change the running site. |
| **Setup check** | on demand | Read-only: which settings are filled in, login, folders, git state, PM2 apps. |

## Production rules (enforced by the workflows)
- **Live server is read-only by default.** Health checks, log reports and the setup check only read.
- **Every change to live needs the owner's approval for that action:** the live deploy runs only by hand,
  only with the phrase `DEPLOY LIVE`, and only if the release is already running on the development server
  ("development first"). Add **Required reviewers** (yourself) to the `SSH_HOST` environment so GitHub also
  asks you to approve every live run.
- **Database backup before every live deploy**; heavy work (backups, reports) runs at the lowest CPU/disk priority.
- The full rules are in `AGENTS.md` §3 of the code repository.

## Safety rules built in
- Fast-forward only: the server never rewrites history.
- Stops (and changes nothing) if someone edited tracked files on the server.
- One deploy at a time per server (lock), and a skip when nothing changed.
- Live database backup before any database update; last 7 kept in `~/kj-backups/` (owner-only access).
- Automatic rollback of the code if the health check fails (database changes are not undone; the backup is there).
- `collectstatic` is **off** by default because the code repository tracks `staticfiles/`; set `COLLECTSTATIC=true` only if that changes.

## One-time setup (repository owner)

### 1. On each server
1. Create a deploy key pair just for this (no passphrase): `ssh-keygen -t ed25519 -f kj_deploy -C kj-actions`.
2. Add `kj_deploy.pub` to `~/.ssh/authorized_keys` of the user that owns the app folder and runs PM2.
3. Make sure that user can already run `git pull` in the app folder (the server's own access to the private repo), and that `pm2`, `curl`, `flock` and (live) `mysqldump` are installed.
4. Optional, for "slowest pages": add `$request_time` as the **last** field of the nginx `log_format`.
5. Run `ssh-keyscan -H <server>` from your computer and keep the output for `SSH_KNOWN_HOSTS`.

### 2. In GitHub: Settings → Environments
The live server's settings are in the environment named **`SSH_HOST`**; the development server's in **`dev`**.
Add these to **each** environment:

| Kind | Name | Example / meaning |
|---|---|---|
| Secret | `SSH_HOST` | server address |
| Secret | `SSH_USER` | e.g. `ubuntu` |
| Secret | `SSH_KEY` | contents of the private key `kj_deploy` |
| Secret | `SSH_KNOWN_HOSTS` | output of `ssh-keyscan -H <server>` |
| Secret | `SSH_PORT` | only if not 22 |
| Secret | `APP_DIR` | app folder on the server |
| Variable | `BRANCH` | `dev` on dev, `master` on live |
| Variable | `PM2_APPS` | e.g. `kahaanjewels_production,kahaanjewels_celery,kahaanjewels_scheduler` |
| Variable | `HEALTH_URL` | e.g. `http://127.0.0.1:5005/` (gunicorn on the server) |
| Variable | `HEALTH_HOST` | the site's domain (sent as Host header) |
| Variable | `BACKUP_DB` | `true` on live |
| Variable | `NGINX_ACCESS_LOG` | default `/var/log/nginx/access.log` |
| Variable | `AUTO_DEPLOY` | `true` to deploy automatically every 10 min |

### 3. Settings → Secrets and variables → Actions → Variables (repository level)
- `UPTIME_URLS` — space-separated, e.g. `https://kahaanjewels.com/ https://<dev site>/`

### 4. Try it
Actions → **Deploy** → Run workflow → target `dev`. Then **Server logs report** → Run workflow.
When both look right, set `AUTO_DEPLOY=true` (dev first, live later).

Note: GitHub pauses scheduled workflows in a public repository after 60 days
without any commit; re-enable them from the Actions tab if that happens.
