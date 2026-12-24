# Server automation

Deploys, daily log reports and uptime checks for the development and live
servers, run by GitHub Actions.

## Privacy rule (this repository is public)
- Nothing private or server-related is written here or printed in the run logs:
  no addresses, users, folder paths, app names, keys, log lines, errors or results.
- Server settings live only in GitHub **secrets/variables**.
- Every job prints a single line, `OK` or `FAILED`. The **full output** is saved on
  the server (owner-only) and pushed to the branch **`ops-reports`** of the
  **private code repository**. Read results there.

| Workflow | When | What it does |
|---|---|---|
| **Deploy** | dev: every 10 min (when `AUTO_DEPLOY` = `true`) and on demand · live: by hand only | Pulls the branch from the private code repository; backup → update code → packages if needed → system check → database update → reload apps → health check; automatic code rollback if unhealthy. |
| **Release to live** | by hand only, after the owner approved it (`PREPARE LIVE`, then `DEPLOY LIVE`) | Step 1: backup and practice on a copy, the site does not change. Step 2: the release; goes back by itself when something is wrong. |
| **Server logs report** | daily 07:00 IST and on demand | Traffic, errors, slow pages, app restarts, disk and memory (saved privately). |
| **Uptime check** | every 15 min | Counts sites that do not answer; a failure e-mails the repository owner. |
| **Live server snapshot** | by hand only (`SNAPSHOT LIVE`) | Backup and saves server-only code to a private branch. Does not change the running site. |
| **Setup check** | on demand | Shows which settings are filled in (names only); the read-only server check is saved privately. |

## Production rules (enforced by the workflows)
- **Live server is read-only by default.** Log reports and the setup check only read.
- **Every change to live needs the owner's approval for that action:** the live deploy runs only by hand,
  only with the phrase `DEPLOY LIVE`, and only if the release is already running on the development server
  ("development first"). Add **Required reviewers** (yourself) to the live environment so GitHub also
  asks you to approve every live run.
- **Database backup before every live deploy**; heavy work runs at the lowest CPU/disk priority.
- The full rules are in `AGENTS.md` §3 of the private code repository.

## Safety rules built in
- Fast-forward only: the server never rewrites history.
- Stops (and changes nothing) if someone edited tracked files on the server.
- One deploy at a time per server (lock), and a skip when nothing changed.
- Automatic rollback of the code if the health check fails (database changes are not undone; the backup is there).
- `collectstatic` is off by default; set `COLLECTSTATIC=true` only if that changes.

## One-time setup (repository owner)

### 1. On each server
1. Create a deploy key pair just for this (no passphrase): `ssh-keygen -t ed25519 -f kj_deploy -C kj-actions`.
2. Add `kj_deploy.pub` to `~/.ssh/authorized_keys` of the user that owns the app folder and runs PM2.
3. Make sure that user can already run `git pull` in the app folder (the server's own access to the private repo), and that `pm2`, `curl`, `flock` and (live) `mysqldump` are installed.
4. Optional, for "slowest pages": add `$request_time` as the **last** field of the nginx `log_format`.
5. Run `ssh-keyscan -H <server>` from your computer and keep the output for `SSH_KNOWN_HOSTS`.

### 2. In GitHub: Settings → Environments
The live server's settings are in the live environment; the development server's in **`dev`**.
Add these to **each** environment:

| Kind | Name | Example / meaning |
|---|---|---|
| Secret | `SSH_HOST` | server address |
| Secret | `SSH_USER` | server user |
| Secret | `SSH_KEY` | contents of the private key `kj_deploy` |
| Secret | `SSH_KNOWN_HOSTS` | output of `ssh-keyscan -H <server>` |
| Secret | `SSH_PORT` | only if not 22 |
| Secret | `APP_DIR` | app folder on the server |
| Variable | `BRANCH` | `dev` on dev, `master` on live |
| Variable | `PM2_APPS` | comma-separated PM2 app names |
| Variable | `HEALTH_URL` | local app address on the server |
| Variable | `HEALTH_HOST` | the site's domain (sent as Host header) |
| Variable | `BACKUP_DB` | `true` on live |
| Variable | `NGINX_ACCESS_LOG` | default `/var/log/nginx/access.log` |
| Variable | `AUTO_DEPLOY` | `true` to deploy automatically every 10 min |

### 3. Settings → Secrets and variables → Actions → Variables (repository level)
- `UPTIME_URLS` — space-separated site addresses

### 4. Try it
Actions → **Deploy** → Run workflow → target `dev`. Then **Server logs report** → Run workflow, and read the results in the private repository's `ops-reports` branch.
When both look right, set `AUTO_DEPLOY=true` (dev first, live later).

Note: GitHub pauses scheduled workflows in a public repository after 60 days
without any commit; re-enable them from the Actions tab if that happens.
