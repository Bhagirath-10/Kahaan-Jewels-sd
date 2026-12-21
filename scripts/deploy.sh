#!/usr/bin/env bash
# Kahaan Jewels — server-side deploy script.
#
# Runs ON the server (sent over SSH by .github/workflows/deploy.yml). It never
# contains secrets: everything comes from the arguments below or the server.
#
# Usage: deploy.sh APP_DIR BRANCH PM2_APPS HEALTH_URL HEALTH_HOST BACKUP_DB FORCE [VERIFIED_ON_DEV_SHA]
#   APP_DIR      git checkout of the private kahaanJewels repo on the server
#   BRANCH       branch this server follows (e.g. dev or master)
#   PM2_APPS     comma-separated PM2 app names to reload
#   HEALTH_URL   URL checked after reload (e.g. http://127.0.0.1:5005/)
#   HEALTH_HOST  Host header for the health check (the site's domain)
#   BACKUP_DB    "true" = dump the database before every deploy (use on live)
#   FORCE        "true" = deploy even if there is no new commit
#   VERIFIED_ON_DEV_SHA  (live only) commit running on the development server;
#                the release must already be contained in it ("development first").
#
# Safety: fast-forward only, stops if the server has edited tracked files,
# database backup before migrations (live), health check after reload, and an
# automatic return to the previous version if the health check fails.
set -Eeuo pipefail

APP_DIR="${1:?APP_DIR}"; BRANCH="${2:?BRANCH}"; PM2_APPS="${3:?PM2_APPS}"
HEALTH_URL="${4:?HEALTH_URL}"; HEALTH_HOST="${5:-}"; BACKUP_DB="${6:-false}"; FORCE="${7:-false}"; DEV_SHA="${8:-}"
PYTHON="${PYTHON:-python3}"
LOG_FILE="${HOME}/kj-deploy.log"
BACKUP_DIR="${HOME}/kj-backups"
KEEP_BACKUPS=7

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" | tee -a "$LOG_FILE"; }
fail() { log "FAILED: $*"; exit 1; }

cd "$APP_DIR" || fail "app folder not found"
[ -f .venv/bin/activate ] && . .venv/bin/activate
[ -f venv/bin/activate ] && . venv/bin/activate

exec 9>"${HOME}/.kj-deploy.lock"
flock -n 9 || { log "another deploy is running; skipping"; exit 0; }

git fetch --quiet origin "$BRANCH"
PREV=$(git rev-parse HEAD)
NEXT=$(git rev-parse "origin/$BRANCH")
if [ "$PREV" = "$NEXT" ] && [ "$FORCE" != "true" ]; then
  echo "No new commits on $BRANCH (at ${PREV:0:8}); nothing to deploy."
  exit 0
fi
if ! git diff --quiet || ! git diff --cached --quiet; then
  fail "tracked files were edited on the server; deploy stopped so nothing is overwritten (run 'git status' there)"
fi
git merge-base --is-ancestor "$PREV" "$NEXT" || fail "server is not behind origin/$BRANCH (history differs); deploy by hand"
if [ -n "$DEV_SHA" ]; then
  git fetch --quiet origin dev || true
  git cat-file -e "${DEV_SHA}^{commit}" 2>/dev/null && git merge-base --is-ancestor "$NEXT" "$DEV_SHA" \
    || fail "release ${NEXT:0:8} is not yet running on the development server; deploy and check it there first"
  log "development-first check passed (dev runs ${DEV_SHA:0:8})"
fi

log "deploy $BRANCH ${PREV:0:8} -> ${NEXT:0:8}"
CHANGED=$(git diff --name-only "$PREV" "$NEXT")

if [ "$BACKUP_DB" = "true" ]; then
  mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
  OUT="$BACKUP_DIR/db-$(date -u +%Y%m%d-%H%M%S)-${PREV:0:8}.sql.gz"
  # Read connection details from Django itself, so no password is stored here.
  "$PYTHON" manage.py shell -c "
from django.conf import settings as s; d=s.DATABASES['default']
print(d['HOST'] or '127.0.0.1'); print(d.get('PORT') or 3306); print(d['USER']); print(d['PASSWORD']); print(d['NAME'])" 2>/dev/null \
  | { read -r H; read -r P; read -r U; read -r PW; read -r N;
      MYSQL_PWD="$PW" mysqldump --single-transaction --quick --routines -h "$H" -P "$P" -u "$U" "$N"; } \
  | nice -n 19 gzip > "$OUT" || fail "database backup failed; nothing was changed"
  chmod 600 "$OUT"
  ls -1t "$BACKUP_DIR"/db-*.sql.gz | tail -n +$((KEEP_BACKUPS + 1)) | xargs -r rm -f
  log "database backup saved ($(du -h "$OUT" | cut -f1))"
fi

reload() {
  IFS=',' read -ra APPS <<< "$PM2_APPS"
  for a in "${APPS[@]}"; do pm2 reload "$a" --update-env >/dev/null; done
}
healthy() {
  local code i
  for i in $(seq 1 12); do
    code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' ${HEALTH_HOST:+-H "Host: $HEALTH_HOST"} "$HEALTH_URL" || true)
    [ "$code" = "200" ] && return 0
    sleep 5
  done
  log "health check gave HTTP $code"; return 1
}
rollback() {
  log "rolling back to ${PREV:0:8}"
  git reset --quiet --hard "$PREV"
  echo "$CHANGED" | grep -qx 'req.txt' && "$PYTHON" -m pip install -q -r req.txt
  reload
  healthy && log "rollback OK (note: database changes are not undone; a backup is in $BACKUP_DIR)" \
          || log "rollback ALSO unhealthy — check the server now"
  exit 1
}
trap rollback ERR

git merge --quiet --ff-only "$NEXT"
if echo "$CHANGED" | grep -qx 'req.txt'; then log "installing packages"; nice -n 10 "$PYTHON" -m pip install -q -r req.txt; fi
"$PYTHON" manage.py check --fail-level ERROR >/dev/null
"$PYTHON" manage.py migrate --noinput | tail -n 20
if [ "${COLLECTSTATIC:-false}" = "true" ]; then "$PYTHON" manage.py collectstatic --noinput >/dev/null; fi
reload
healthy || rollback
trap - ERR
log "deploy OK at ${NEXT:0:8}"
git log --oneline "$PREV..$NEXT" | head -n 30
