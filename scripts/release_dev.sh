#!/usr/bin/env bash
# Release the "dev" branch to the DEVELOPMENT folder only (PM2 app ending in "-dev").
# Never touches the live folder, the live database or shared Python packages.
#   release_dev.sh BRANCH   (normally: dev)
# Steps: lock -> checks (no local edits, new code passes "check", site host allowed) -> backups
# (code files + non-locking dev database dump) -> code update -> database updates -> changed
# static files copied into the collected folder -> reload -> health check. On failure before the
# database step: old code back. After it: old code back, database backup kept for a manual restore.
set -Eeuo pipefail
BRANCH="${1:-dev}"
log() { echo "[$(date -u +%H:%M:%S)] $*"; }
fail() { log "STOP: $*"; exit 1; }
trap 'log "STOP: command failed at line $LINENO: $BASH_COMMAND"' ERR

APP_DIR=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
[ -d "$APP_DIR/.git" ] || fail "development folder not found"
cd "$APP_DIR"
exec 9>"$APP_DIR/.git/kj-deploy.lock"; flock -n 9 || fail "another deploy is running"
G() { git -c core.fileMode=false "$@"; }
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done

WEB_APPS=$(pm2 jlist | python3 -c "
import json,sys,os
d=os.path.realpath(sys.argv[1])
print(','.join(p['name'] for p in json.load(sys.stdin) if os.path.realpath(p['pm2_env'].get('pm_cwd','') or '/')==d))" "$APP_DIR")
[ -n "$WEB_APPS" ] || fail "no PM2 app runs from the development folder"
PORT=$(grep -E "^\s*bind\s*=" gunicorn-cfg.py | head -1 | sed -E "s/.*:([0-9]+).*/\1/")
SITES=$(grep -rlE "[:/]${PORT}([^0-9]|$)" /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null | xargs -r grep -hE '^\s*server_name' | sed -E 's/^\s*server_name//; s/;//' | tr ' ' '\n' | grep -v '^$' | sort -u || true)
log "apps: $WEB_APPS | port: $PORT | sites: $(echo $SITES)"
HOST1=$(echo "$SITES" | head -1)
code_of() { curl -s -o /dev/null -m 25 -w '%{http_code}' ${1:+-H "Host: $1"} "http://127.0.0.1:${PORT}${2:-/}" || true; }
healthy() {
  local i c
  for i in $(seq 1 15); do c=$(code_of "$HOST1" /); case "$c" in 200|301|302) return 0;; esac; sleep 5; done
  log "health check gave HTTP $c"; return 1
}
healthy || fail "the development site is not healthy BEFORE the release"

G fetch -q origin "$BRANCH" || fail "cannot fetch $BRANCH"
PREV=$(git rev-parse HEAD); NEXT=$(git rev-parse FETCH_HEAD)
# pages ask for a file that is not in the manifest under a name with its content hash
# (name.<hash>.ext): make sure that copy exists for every such file, also from earlier releases
hashed_copies() {
umask 022
"$PY" manage.py shell 2>/dev/null <<'PY' | grep '^  hashed' || log "hashed copies could not be made"
import filecmp, os, shutil
from django.contrib.staticfiles.storage import staticfiles_storage as st
new = have = 0
for d, _, names in os.walk('static'):
    for n in names:
        rel = os.path.relpath(os.path.join(d, n), 'static').replace(os.sep, '/')
        if rel in getattr(st, 'hashed_files', {}):
            continue
        if not st.exists(rel) or not filecmp.cmp(os.path.join(d, n), st.path(rel), shallow=False):
            os.makedirs(os.path.dirname(st.path(rel)), exist_ok=True); shutil.copy2(os.path.join(d, n), st.path(rel))
        target = st.path(st.hashed_name(rel))
        if os.path.exists(target): have += 1
        else: shutil.copy2(st.path(rel), target); new += 1
print('  hashed copies: %d made, %d already there' % (new, have))
PY
# the web server runs as another user: public styles, scripts and pictures must be readable for it
echo "  made readable for the web server: $(find staticfiles \( -type f ! -perm -o=r -o -type d ! -perm -o=rx \) -print | wc -l)"
find staticfiles -type d ! -perm -o=rx -exec chmod go+rx {} + ; find staticfiles -type f ! -perm -o=r -exec chmod go+r {} +
}
# quick page check: main pages answer without server errors
CH=""
page_check() {
log "page check (Host: ${HOST1:-none}):"
bad=0
for u in / /diamonds/ /lab-grown-diamonds/ /jewellery/ /blogs/ /login/ /register/ /contact-us/ /sitemap.xml /robots.txt; do
  c=$(code_of "$HOST1" "$u"); echo "  $u $c"; case "$c" in 5*|000) bad=$((bad+1));; esac
done
for f in $CH; do c=$(code_of "$HOST1" "/static/$f"); [ "$c" = 200 ] || { echo "  /static/$f $c"; bad=$((bad+1)); }; done
# every style, script and picture the home page really asks for
PUB=$(grep -RlE "[:/]${PORT}([^0-9]|$)" /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null | xargs -r grep -hE '^\s*server_name' | sed -E 's/^\s*server_name//; s/;//' | tr ' ' '\n' | grep -E '^[a-z].*\.' | sort -u | head -1 || true)
pub_code() { curl -sk -o /dev/null -m 25 --resolve "$PUB:443:127.0.0.1" -w '%{http_code}' "https://$PUB$1" || true; }
HOMEHTML=$(curl -s -m 40 ${HOST1:+-H "Host: $HOST1"} "http://127.0.0.1:${PORT}/" || true)
n=0; for f in $(grep -oE "(src|href)=[\"']/static/[^\"'?#]+" <<<"$HOMEHTML" | sed -E "s/^[a-z]+=.//" | sort -u); do
  n=$((n+1)); c=$(code_of "$HOST1" "$f"); [ "$c" = 200 ] || { echo "  $f $c"; bad=$((bad+1)); }
  [ -z "$PUB" ] || { c=$(pub_code "$f"); [ "$c" = 200 ] || { echo "  public address: $f $c"; bad=$((bad+1)); }; }; done
log "public address checked: $([ -n "$PUB" ] && echo yes || echo no)"; log "home page files checked: $n"; [ "$n" -gt 10 ] || bad=$((bad+1))
[ "$bad" = 0 ] || fail "$bad page(s) or file(s) failed after the release (code stays; check the report)"
}
if [ "$PREV" = "$NEXT" ]; then
  trap - ERR
  log "the development folder already runs ${NEXT:0:8}: checking its style, script and picture files only"
  hashed_copies; page_check; log "DONE: development runs ${NEXT:0:8}"; exit 0
fi
EDITS=$(G diff --name-only -- . ':(exclude)staticfiles' | grep -v __pycache__ || true)
[ -z "$EDITS" ] || { echo "$EDITS" | head; fail "the folder has $(echo "$EDITS" | wc -l) edited file(s); nothing changed"; }
log "release ${PREV:0:8} -> ${NEXT:0:8} ($(git rev-list --count "$PREV..$NEXT") commits, $(git diff --name-only "$PREV" "$NEXT" | wc -l) files)"

# trial in a temporary folder: system check + every site name allowed by the new settings
T=$(mktemp -d /tmp/kj-release-XXXX)
G worktree add -q --detach "$T" "$NEXT"
ln -s "$APP_DIR/.env" "$T/.env"
TRIAL=$(cd "$T" && SITES="$SITES" nice -n 10 "$PY" manage.py shell -c "
import os
from django.conf import settings as s
from django.http.request import validate_host
bad=[h for h in os.environ.get('SITES','').split() if not validate_host(h, s.ALLOWED_HOSTS)]
print('NOT_ALLOWED', ' '.join(bad) if bad else '-')" 2>&1 | tail -1)
CHECK=$(cd "$T" && nice -n 10 "$PY" manage.py check 2>&1 | tail -3)
G worktree remove --force "$T"; rm -rf "$T"; G worktree prune
echo "$CHECK" | grep -q "no issues" || { echo "$CHECK"; fail "the new code fails the system check here"; }
case "$TRIAL" in "NOT_ALLOWED -") log "all development site names are allowed by the new settings";; *) fail "site names not allowed by the new settings: $TRIAL";; esac

# backups
BK="$HOME/kj-backups"; mkdir -p "$BK"; chmod 700 "$BK"; TS=$(date -u +%Y%m%d-%H%M%S)
"$PY" manage.py shell -c "
from django.conf import settings as s; d=s.DATABASES['default']
print(d['HOST'] or '127.0.0.1'); print(d.get('PORT') or 3306); print(d['USER']); print(d['PASSWORD']); print(d['NAME'])" 2>/dev/null \
| { read -r H; read -r P; read -r U; read -r PW; read -r N;
    case "$N" in *prod*|*production*) echo "refusing: database name looks like production" >&2; exit 1;; esac
    MYSQL_PWD="$PW" nice -n 19 mysqldump --single-transaction --quick --routines -h "$H" -P "$P" -u "$U" "$N" 2>/dev/null; } \
| nice -n 19 gzip > "$BK/devdb-$TS-before-release.sql.gz"
[ "$(stat -c %s "$BK/devdb-$TS-before-release.sql.gz")" -gt 10000 ] || fail "development database backup failed; nothing changed"
git diff --name-only "$PREV" "$NEXT" | while read -r f; do [ -e "$f" ] && echo "$f"; done | tar -czf "$BK/devcode-$TS.tgz" -T - 2>/dev/null || true
[ -f staticfiles/staticfiles.json ] && cp -p staticfiles/staticfiles.json "$BK/devstaticmanifest-$TS.json"
chmod 600 "$BK"/*; log "backups saved (database $(du -h "$BK/devdb-$TS-before-release.sql.gz" | cut -f1))"

MIGRATED=no
rollback() {
  trap - ERR
  log "ROLLING BACK the code to ${PREV:0:8}"
  G checkout -q -f "$PREV" -- . 2>/dev/null; G reset -q --hard "$PREV" || true
  [ -f "$BK/devstaticmanifest-$TS.json" ] && cp -p "$BK/devstaticmanifest-$TS.json" staticfiles/staticfiles.json
  IFS=',' read -ra W <<< "$WEB_APPS"; for a in "${W[@]}"; do pm2 restart "$a" >/dev/null; done
  healthy && log "rollback OK (old code running)" || log "rollback ALSO unhealthy - check the development server"
  [ "$MIGRATED" = yes ] && log "database was updated; backup kept: devdb-$TS-before-release.sql.gz"
  exit 1
}
trap rollback ERR

# code (normal file rights; backups above stay private)
umask 022
G merge -q --ff-only "$NEXT" 2>/dev/null || G reset -q --hard "$NEXT"
log "code now at $(git rev-parse --short HEAD)"

# database
log "database updates:"
MIGRATED=yes
MOUT=$(nice -n 10 "$PY" manage.py migrate --noinput 2>&1) || { echo "$MOUT" | tail -25; log "migrate failed"; false; }
echo "$MOUT" | grep -E "Applying|No migrations" | sed 's/^/  /' || true

# static files changed by this release: copy into the collected folder; drop their old entries
# from the manifest so pages ask for the new file (not an old hashed copy)
CH=$(git diff --name-only "$PREV" "$NEXT" -- static | sed 's#^static/##')
if [ -n "$CH" ]; then
  for f in $CH; do
    if [ -f "static/$f" ]; then mkdir -p "staticfiles/$(dirname "$f")"; cp -p "static/$f" "staticfiles/$f"; fi
  done
  if [ -f staticfiles/staticfiles.json ]; then
    CH="$CH" "$PY" - <<'PY'
import json, os
p='staticfiles/staticfiles.json'; d=json.load(open(p))
names=os.environ['CH'].split(); n=0
for k in names:
    if d.get('paths',{}).pop(k, None) is not None: n+=1
json.dump(d, open(p,'w'))
print(f"  manifest: {n} old entries dropped")
PY
  fi
  log "static files updated: $(echo "$CH" | wc -l)"
fi

hashed_copies

# keep the development site apart from the live site on this shared server: its own cache
# prefix and Redis database (cache + sessions) and background jobs run in-process (the only job
# worker on the server belongs to the live site and uses the live database). Values are not secret.
if grep -q "KJ_RUN_TASKS_IN_PROCESS" config/settings.py; then
  cp -p .env "$BK/devenv-$TS.bak"; chmod 600 "$BK/devenv-$TS.bak"
  added=""
  for kv in CACHE_KEY_PREFIX=kahaan-dev REDIS_CACHE_DB=2 KJ_RUN_TASKS_IN_PROCESS=True; do
    k=${kv%%=*}; grep -qE "^${k}=" .env || { printf '\n%s\n' "$kv" >> .env; added="$added $k"; }
  done
  log "development isolation settings:${added:- already present}"
fi

# reload (restart so the manifest and settings are re-read)
IFS=',' read -ra W <<< "$WEB_APPS"; for a in "${W[@]}"; do pm2 restart "$a" >/dev/null; done
sleep 8
healthy || { log "site unhealthy after the release"; false; }
trap - ERR
log "site healthy after the release"
if grep -q "KJ_RUN_TASKS_IN_PROCESS" config/settings.py; then
  "$PY" manage.py shell -c "
from django.conf import settings as s
c=s.CACHES['default']
ok = c.get('KEY_PREFIX') != 'kahaan' or 'redis' not in c['BACKEND'].lower()
print('cache prefix', c.get('KEY_PREFIX'), '| redis db', str(c.get('LOCATION','')).rsplit('/',1)[-1], '| jobs in-process', getattr(s,'CELERY_TASK_ALWAYS_EAGER',False), '| separate from live:', ok and getattr(s,'CELERY_TASK_ALWAYS_EAGER',False))" 2>&1 | tail -1 | sed 's/^/  /'
fi

page_check
log "DONE: development runs $(git rev-parse --short HEAD)"
