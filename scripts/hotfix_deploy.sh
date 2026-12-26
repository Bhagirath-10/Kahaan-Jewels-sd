#!/usr/bin/env bash
# Apply a small hotfix commit to an app folder WITHOUT pulling anything else.
#
#   hotfix_deploy.sh TARGET(live|dev) LIVE_APP_DIR BRANCH HEALTH_HOST [RUN_TEST]
#
# The hotfix branch must be "the commit this folder runs now" + the fix. Steps:
#   1. find the folder (dev = the PM2 app ending in "-dev"), take a lock
#   2. check the folder's files equal the hotfix's parent commit (else stop, change nothing)
#   3. live: non-locking database backup + copy of the files that will change
#   4. move git to the parent commit (files untouched), fast-forward to the hotfix
#   5. system check, reload the web app(s), restart the scheduler of that folder
#   6. health check on the folder's own gunicorn port; on failure put the old files back
#   7. dev only, optional: run the hotfix's own test file
# Runs ON the server through private_run.sh (output stays private).
set -Eeuo pipefail
TARGET="$1"; LIVE_DIR="$2"; BRANCH="$3"; HEALTH_HOST="${4:-}"; RUN_TEST="${5:-}"
log() { echo "[$(date -u +%H:%M:%S)] $*"; }
fail() { log "STOP: $*"; exit 1; }
trap 'log "STOP: command failed at line $LINENO: $BASH_COMMAND"' ERR

if [ "$TARGET" = "dev" ]; then
  APP_DIR=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
else
  APP_DIR="$LIVE_DIR"
fi
[ -d "$APP_DIR/.git" ] || fail "app folder not found"
cd "$APP_DIR"
exec 9>"$APP_DIR/.git/kj-deploy.lock"; flock -n 9 || fail "another deploy is running"
G() { git -c core.fileMode=false "$@"; }

G fetch -q origin "$BRANCH" || fail "cannot fetch $BRANCH"
NEXT=$(git rev-parse FETCH_HEAD)
PREV=$(git rev-parse HEAD)
# The base is the commit the folder runs now when the hotfix branch builds on it (one or more
# hotfix commits on top); otherwise the hotfix's parent, which the files must then match.
if [ "$PREV" != "$NEXT" ] && git merge-base --is-ancestor "$PREV" "$NEXT"; then BASE="$PREV"; else BASE=$(git rev-parse "$NEXT^"); fi
[ "$PREV" != "$NEXT" ] || fail "the folder already runs this hotfix; nothing to do"
CHANGED=$(git diff --name-only "$BASE" "$NEXT")
log "folder runs ${PREV:0:8}; hotfix ${NEXT:0:8} on top of ${BASE:0:8}"
log "files in the hotfix:"; echo "$CHANGED" | sed 's/^/  /'

# 2. the working files must already equal the hotfix's parent (ignoring .env, which is never touched)
# (a temporary index holding BASE, so files that are untracked here but part of BASE are compared too)
TMPIDX=$(mktemp); trap 'rm -f "$TMPIDX"' EXIT
GIT_INDEX_FILE="$TMPIDX" git read-tree "$BASE"
DIFF=$(GIT_INDEX_FILE="$TMPIDX" G diff --name-only -- . ':(exclude).env' ':(exclude).env.example' ':(exclude)staticfiles' | grep -v '__pycache__/' || true)
[ -z "$DIFF" ] || { echo "$DIFF" | head -20; fail "the folder differs from the hotfix base in $(echo "$DIFF" | wc -l) file(s); nothing changed"; }
log "folder matches the hotfix base"

# Python and apps of this folder
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
read -r WEB_APPS SCHED_APPS < <(pm2 jlist | python3 -c "
import json,sys,os
d=os.path.realpath(sys.argv[1]); web=[]; sch=[]
for p in json.load(sys.stdin):
    e=p['pm2_env']
    if os.path.realpath(e.get('pm_cwd','') or '/') != d: continue
    a=' '.join(map(str,e.get('args') or []))
    if 'gunicorn' in (e.get('pm_exec_path') or ''): web.append(p['name'])
    elif 'run_apscheduler' in a: sch.append(p['name'])
print(','.join(web) or '-', ','.join(sch) or '-')" "$APP_DIR")
PORT=$(grep -E "^\s*bind\s*=" gunicorn-cfg.py | head -1 | sed -E "s/.*:([0-9]+).*/\1/")
HEALTH_URL="http://127.0.0.1:${PORT}/"
if [ -z "$HEALTH_HOST" ]; then
  # the site name nginx serves for this port
  HEALTH_HOST=$(grep -rlE "127\.0\.0\.1:${PORT}|localhost:${PORT}" /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null | head -1 \
    | xargs -r grep -hE '^\s*server_name' | head -1 | awk '{print $2}' | tr -d ';' || true)
fi
log "web apps: $WEB_APPS | scheduler: $SCHED_APPS | health: port $PORT"

healthy() {
  local code i
  for i in $(seq 1 12); do
    code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' ${HEALTH_HOST:+-H "Host: $HEALTH_HOST"} "$HEALTH_URL" || true)
    case "$code" in 200|301|302) return 0;; esac
    sleep 5
  done
  log "health check gave HTTP $code"; return 1
}
reload_apps() {
  local a
  IFS=',' read -ra W <<< "$WEB_APPS"; for a in "${W[@]}"; do [ "$a" = "-" ] || pm2 reload "$a" >/dev/null; done
  IFS=',' read -ra S <<< "$SCHED_APPS"; for a in "${S[@]}"; do [ "$a" = "-" ] || pm2 restart "$a" >/dev/null; done
}
healthy || fail "the site is not healthy BEFORE the change; not deploying"

# 3. backups
BK="$HOME/kj-backups"; mkdir -p "$BK"; chmod 700 "$BK"; TS=$(date -u +%Y%m%d-%H%M%S)
tar -czf "$BK/hotfix-files-$TARGET-$TS.tgz" $CHANGED 2>/dev/null || true
if [ "$TARGET" = "live" ]; then
  "$PY" manage.py shell -c "
from django.conf import settings as s; d=s.DATABASES['default']
print(d['HOST'] or '127.0.0.1'); print(d.get('PORT') or 3306); print(d['USER']); print(d['PASSWORD']); print(d['NAME'])" 2>/dev/null \
  | { read -r H; read -r P; read -r U; read -r PW; read -r N;
      MYSQL_PWD="$PW" nice -n 19 mysqldump --single-transaction --quick --routines -h "$H" -P "$P" -u "$U" "$N"; } \
  | nice -n 19 gzip > "$BK/db-$TS-before-hotfix.sql.gz" || { rm -f "$BK/db-$TS-before-hotfix.sql.gz"; fail "database backup failed; nothing changed"; }
  chmod 600 "$BK"/*; log "database backup saved ($(du -h "$BK/db-$TS-before-hotfix.sql.gz" | cut -f1))"
fi

rollback() {
  trap - ERR
  log "ROLLING BACK"
  G reset -q "$PREV" || true
  for f in $CHANGED; do
    if git cat-file -e "$BASE:$f" 2>/dev/null; then git show "$BASE:$f" > "$f"; else rm -f "$f"; fi
  done
  reload_apps
  healthy && log "rollback OK" || log "rollback ALSO unhealthy — check the server now"
  exit 1
}
trap rollback ERR

# 4. move git to the base (files untouched) and fast-forward to the hotfix
G reset -q "$BASE"
G merge -q --ff-only "$NEXT"
log "code now at ${NEXT:0:8}"

# 5. check and reload
"$PY" manage.py check >/dev/null 2>&1 || { log "system check failed"; false; }
# a hotfix can bring its own small database step (the backup above was made before it)
if grep -qE '/management/commands/hotfix_step\.py$' <<< "$(tr ' ' '\n' <<< "$CHANGED")"; then
  "$PY" manage.py hotfix_step >/dev/null 2>&1 || { log "the database step of the hotfix failed"; false; }
  log "database step of the hotfix done"
fi
reload_apps
sleep 5
healthy || { log "site unhealthy after reload"; false; }
log "site healthy after the hotfix"
trap - ERR

# 7. dev only: run the hotfix's own test
if [ "$TARGET" = "dev" ] && [ -n "$RUN_TEST" ] && [ -f "$RUN_TEST" ]; then
  log "running $RUN_TEST on the development server"
  out=$(nice -n 10 "$PY" manage.py shell < "$RUN_TEST" 2>&1 | tail -5); echo "$out"
  echo "$out" | grep -q 'fail=0 tracebacks=0' || fail "the test did not pass on development"
fi
log "DONE"
