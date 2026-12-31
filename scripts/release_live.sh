#!/usr/bin/env bash
# Release to the LIVE folder. Two separate steps, each started by hand after the owner's approval:
#   release_live.sh LIVE_DIR EXPECTED_LIVE_COMMIT prepare SITE   backups + practice on a copy; live unchanged
#   release_live.sh LIVE_DIR EXPECTED_LIVE_COMMIT database SITE BRANCH   instead of "prepare" where the site's
#       database account may not make a practice copy: backup, the additions to the live database while the
#       old version keeps running, then the changed pages of the new version with READ-ONLY access
#   release_live.sh LIVE_DIR EXPECTED_LIVE_COMMIT release SITE   the release itself
# Releases exactly the commit that runs on the development server ("development first"), or, with a fifth
# value BRANCH (hotfix/...), only that prepared branch: it must be built on the version live runs now.
# Safety: stops when the live folder is not at the expected commit or has other local edits; needs a
# finished "prepare" for the same commit; server settings stay; signed-in customers stay signed in;
# database updates only add to the database, and the old code can go on with the updated database.
set -Eeuo pipefail
LIVE="${1:?LIVE_DIR}"; EXPECT="${2:?EXPECTED_LIVE_COMMIT}"; MODE="${3:?prepare|database|release}"; SITE="${4:-}"; BRANCH="${5:-}"
case "$MODE" in prepare|database|release) ;; *) echo "STOP: unknown step"; exit 1;; esac

# go on when the connection drops: the work runs in its own session, this shell only waits for it
if [ "${KJ_DETACHED:-}" != 1 ]; then
  L=$(mktemp "$HOME/kj-ops/release-live-XXXXXX.log" 2>/dev/null || mktemp)
  KJ_DETACHED=1 setsid nohup bash "$0" "$@" > "$L" 2>&1 < /dev/null &
  rc=0; wait $! || rc=$?
  cat "$L"; exit $rc
fi

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
fail() { log "STOP: $*"; exit 1; }
trap 'log "STOP: command failed at line $LINENO"' ERR
G() { git -c core.fileMode=false "$@"; }
BK="$HOME/kj-backups"; mkdir -p "$BK"; chmod 700 "$BK"; TS=$(date -u +%Y%m%d-%H%M%S)

cd "$LIVE" && [ -d .git ] || fail "live folder not found"
exec 9>".git/kj-deploy.lock"; flock -n 9 || fail "another release is running"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$PWD/$c" && break; done
apps() { pm2 jlist | python3 -c "
import json,sys,os
live=os.path.realpath(sys.argv[1]); kind=sys.argv[2]
for p in json.load(sys.stdin):
    e=p['pm2_env']; d=os.path.realpath(e.get('pm_cwd','') or '/')
    a=' '.join(map(str,e.get('args') or [])); web='gunicorn' in (e.get('pm_exec_path') or '')
    if kind=='dev' and p['name'].endswith('-dev'): print(d); break
    if d!=live or p['name'].endswith('-dev'): continue
    if (kind=='web')==web and kind!='dev': print(p['name'])" "$LIVE" "$1"; }
DEV=$(apps dev); WEB=$(apps web); JOBS=$(apps jobs)
[ -n "$DEV" ] && [ "$(realpath "$DEV")" != "$(realpath "$LIVE")" ] || fail "development folder not found or the same as live"
[ "$(wc -w <<<"$WEB")" = 1 ] || fail "expected one web app in the live folder"
PREV=$(git rev-parse HEAD)
[ "${PREV:0:8}" = "${EXPECT:0:8}" ] || fail "live runs ${PREV:0:8}, not the expected ${EXPECT:0:8}; look first"
G fetch -q origin "${BRANCH:-dev}" || fail "cannot fetch"
if [ -n "$BRANCH" ]; then
  NEXT=$(git rev-parse FETCH_HEAD)
  git merge-base --is-ancestor "$PREV" "$NEXT" || fail "this branch is not built on the version live runs now"
  git diff --quiet "$PREV" "$NEXT" -- .env .env.example gunicorn-cfg.py requirements.txt media || fail "this branch changes server settings, programs or uploads; use a full release"
else
  NEXT=$(git -C "$DEV" rev-parse HEAD)
  git merge-base --is-ancestor "$NEXT" FETCH_HEAD || fail "the development server runs code that is not in the dev branch"
fi
[ "$PREV" != "$NEXT" ] || fail "live already runs ${NEXT:0:8}"
EDITS=$(G diff --name-only HEAD | grep -v __pycache__ | grep -vxE '\.env(\.example)?|staticfiles/.*' || true)
[ -z "$EDITS" ] || { echo "$EDITS" | head; fail "the live folder has other edited files; nothing changed"; }
[ -s .env ] || fail "server settings file missing"
if [ -n "$BRANCH" ]; then
  # a file of the branch that already lies here without being part of the running version would stop the switch
  LOOSE=$(git diff --name-only --diff-filter=A "$PREV" "$NEXT" | while read -r f; do [ -e "$f" ] && echo "$f"; done || true)
  [ -z "$LOOSE" ] || { echo "$LOOSE" | head; fail "some new files of the branch already exist in the live folder; nothing changed"; }
fi
val() { grep -E "^\s*$1\s*=" gunicorn-cfg.py | head -1 | sed -E 's/^[^=]*=\s*//; s/\s*#.*$//'; }
PORT=$(val bind | grep -oE '[0-9]+' | tail -1)
[ -n "$SITE" ] || SITE=$(grep -RlE "[:/]${PORT}([^0-9]|$)" /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null | xargs -r grep -hE '^\s*server_name' | sed -E 's/^\s*server_name//; s/;//' | tr ' ' '\n' | grep -E '^[a-z].*\.' | sort -u | head -1 || true)
[ -n "$SITE" ] || fail "the public name of the site is unknown"
code_of() { curl -s -o /dev/null -m 30 -w '%{http_code}' -H "Host: $SITE" -H 'X-Forwarded-Proto: https' "http://127.0.0.1:${PORT}$1" || true; }
healthy() { local i c=000; for i in $(seq 1 24); do c=$(code_of /); [ "$c" = 200 ] && return 0; sleep 5; done; log "health check gave $c"; return 1; }
[ "$(code_of /)" = 200 ] || healthy || fail "the live site is not healthy before the release"
log "live ${PREV:0:8} -> ${NEXT:0:8} | site answers on port $PORT | web: $WEB | jobs: $(echo $JOBS)"

T=$(mktemp -d /tmp/kj-live-XXXX); COPY=""
cleanup() { cd "$LIVE"; G worktree remove --force "$T" 2>/dev/null || true; rm -rf "$T"; G worktree prune || true; if [ -n "$COPY" ]; then sql "" -e "drop database if exists \`$COPY\`" && log "practice copy of the database removed"; fi; }
trap cleanup EXIT
G worktree add -q --detach "$T" "$NEXT"; ln -sfn "$LIVE/.env" "$T/.env"

# database access: the site's own account (values stay in this shell)
eval "$("$PY" manage.py shell -c "
import shlex
from django.conf import settings as s
d=s.DATABASES['default']; assert 'mysql' in d['ENGINE'] and not s.DEBUG
for k,v in (('DH',d['HOST'] or '127.0.0.1'),('DP',d.get('PORT') or 3306),('DU',d['USER']),('DW',d['PASSWORD']),('DN',d['NAME'])): print('KJ_%s=%s'%(k,shlex.quote(str(v))))" 2>/dev/null | grep '^KJ_')"
[ -n "${KJ_DN:-}" ] || fail "could not read the database connection"
sql() { local db="$1"; shift; MYSQL_PWD="$KJ_DW" mysql -N -h "$KJ_DH" -P "$KJ_DP" -u "$KJ_DU" ${db:+"$db"} "$@"; }

CHECK=$(cd "$T" && nice -n 10 "$PY" manage.py check 2>&1 | tail -2)
grep -q "no issues" <<<"$CHECK" || { echo "$CHECK"; fail "the new code fails the system check here"; }
(cd "$T" && SITE="$SITE" "$PY" manage.py shell -c "
import os
from django.conf import settings as s
from django.http.request import validate_host
print('HOST_OK' if validate_host(os.environ['SITE'], s.ALLOWED_HOSTS) and validate_host('www.'+os.environ['SITE'].removeprefix('www.'), s.ALLOWED_HOSTS) else 'HOST_BAD')" 2>/dev/null | grep -q HOST_OK) || fail "the site name is not allowed by the new settings"
PLAN=$( (cd "$T" && "$PY" manage.py migrate --plan 2>/dev/null) | grep -cE '^\s*[a-z_]+\.[0-9]{4}' || true)
log "system check fine | database updates waiting: $PLAN"

columns() { sql "" -e "select table_name,column_name,is_nullable,column_default is null,extra from information_schema.columns where table_schema='$1' order by 1,2"; }
# rows of every table: the updates may only add
counts() { local t; sql "$1" -e "select table_name from information_schema.tables where table_schema='$1' and table_type='BASE TABLE' order by 1" | grep -vE '^django_' | while read -r t; do echo "$t $(sql "$1" -e "select count(*) from \`$t\`" 2>/dev/null || echo 0)"; done; }
fewer() { # BEFORE AFTER ALLOWED_PERCENT : tables that lost rows
  awk -v p="$3" 'NR==FNR{a[$1]=$2;next} ($1 in a) && $2+0 < a[$1]*(1-p/100)-(p>0?20:0) {print "  fewer rows:",$1,a[$1],"->",$2; b=1} {s[$1]=1} END{for(t in a) if(!(t in s)){print "  table gone:",t; b=1} exit b}' "$1" "$2"; }
migrate_db() { # DATABASE : updates that database with the new code, old site keeps running
  local out
  out=$(cd "$T" && DATABASE_NAME="$1" WANT="$1" nice -n 10 "$PY" manage.py shell -c "
import os
from django.conf import settings as s
from django.db import connection as c
k=c.cursor(); k.execute('select database()'); print('DB_OK' if k.fetchone()[0]==os.environ['WANT']==s.DATABASES['default']['NAME'] else 'DB_BAD')" 2>/dev/null | tail -1)
  [ "$out" = DB_OK ] || { log "wrong database selected"; return 1; }
  columns "$1" > "$T/.cols_before"
  (cd "$T" && DATABASE_NAME="$1" nice -n 10 "$PY" manage.py migrate --noinput > "$T/.migrate" 2>&1) || { tail -15 "$T/.migrate"; return 1; }
  log "database updates done: $(grep -c 'OK$' "$T/.migrate" || true)"
  # new required columns get a database default, so that the old code can still save its rows
  (cd "$T" && DATABASE_NAME="$1" BEFORE="$T/.cols_before" "$PY" manage.py shell 2>/dev/null <<'PY'
import json, os
from django.apps import apps
from django.db import connection as c
old = {tuple(l.split('\t')[:2]) for l in open(os.environ['BEFORE'])}
tables = {t for t, _ in old}
fields = {(m._meta.db_table, f.column): f for m in apps.get_models(include_auto_created=True) for f in m._meta.concrete_fields}
k = c.cursor()
k.execute("select table_name,column_name,data_type from information_schema.columns where table_schema=database() and is_nullable='NO' and column_default is null and extra not like '%%auto_increment%%' and extra not like '%%DEFAULT_GENERATED%%'")
done = left = 0
for t, col, kind in k.fetchall():
    if t not in tables or (t, col) in old: continue
    f = fields.get((t, col))
    if f is None or not f.has_default() and not f.empty_strings_allowed: left += 1; print('  no default for', t, col); continue
    v = f.get_default()
    if isinstance(v, bool): v = int(v)
    if isinstance(v, (list, dict)): v = json.dumps(v)
    if v is None: left += 1; continue
    q = str(v) if isinstance(v, int) else "('" + str(v).replace('\\', '\\\\').replace("'", "''") + "')"
    k.execute(f"alter table `{t}` alter column `{col}` set default {q}"); done += 1
print(f'  old code can go on: {done} new columns have a default, {left} without')
assert not left
PY
  ) || return 1
}

# opens the pages of that folder's version with the database CHECK_DB. READ_ONLY=1: the database refuses every
# change of this check, and only the pages of the four points and the main pages are opened (CHECK_PAGES)
open_pages() { # FOLDER [LIST OF "who address"]
  (cd "$1" && ONLY="${2:-}" DATABASE_NAME="$CHECK_DB" KJ_READ_ONLY="${READ_ONLY:-}" KJ_PAGES="${CHECK_PAGES:-}" REDIS_PORT=1 CACHE_KEY_PREFIX=kj-practice REDIS_CACHE_DB=3 KJ_RUN_TASKS_IN_PROCESS=True EMAIL_BACKEND=django.core.mail.backends.dummy.EmailBackend \
     WHATSAPP_API_URL=http://127.0.0.1:9/ HTTP_PROXY=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 FTP_ROOT_DIR="$T/ftp" WANT="$CHECK_DB" timeout 2400 nice -n 19 "$PY" manage.py shell 2>"$T/.pages") <<'PY'
import logging, os, re, time, traceback
logging.disable(logging.CRITICAL)
from django.conf import settings as s
from django.contrib.auth import get_user_model
from django.db import connection
from django.db.models import Count
from django.test import Client
from django.urls import URLPattern, URLResolver, get_resolver
READ_ONLY = os.environ.get('KJ_READ_ONLY') == '1'
if READ_ONLY:
    from django.db.backends.signals import connection_created
    WRITES = re.compile(r'\s*(insert|update|delete|replace|truncate|alter|create|drop|rename|lock)\b', re.I)
    def leave_out(execute, sql, params, many, context):
        if not WRITES.match(sql): return execute(sql, params, many, context)
        cursor = context['cursor']  # nothing is sent; the page goes on as if one row was saved
        while hasattr(cursor, 'cursor'): cursor = cursor.cursor
        cursor.rowcount, cursor.lastrowid = 1, 2000000000
    def only_read(connection, **kwargs):  # for every connection of this check, also those of its threads
        with connection.connection.cursor() as c: c.execute('set session transaction read only')
        try:
            with connection.connection.cursor() as c: c.execute('set session max_execution_time=25000')
        except Exception: pass
        connection.execute_wrappers.append(leave_out)
    kind = type(connection.features); kind.can_return_columns_from_insert = kind.can_return_rows_from_bulk_insert = False
    connection.close(); connection_created.connect(only_read, weak=False)
    connection.ensure_connection()
    try:
        with connection.connection.cursor() as c: c.execute('update django_migrations set name=name where id=-1')
        raise SystemExit('this check could change the database')
    except Exception as e: assert e.args and e.args[0] == 1792, e
    print('   the database refuses changes of this check: yes')
    s.SESSION_ENGINE = 'django.contrib.sessions.backends.signed_cookies'  # the sign-in stays in this check
k = connection.cursor(); k.execute('select database()'); assert k.fetchone()[0] == os.environ['WANT']
# no mails, not the shared cache, no job for the workers of the site
assert 'dummy' in s.EMAIL_BACKEND and s.CACHES['default'].get('KEY_PREFIX') != 'kahaan' and s.CELERY_TASK_ALWAYS_EAGER
# this copy has no collected css and pictures; the release itself makes and checks them
s.STORAGES = {**s.STORAGES, 'staticfiles': {'BACKEND': 'django.contrib.staticfiles.storage.StaticFilesStorage'}}
SKIP = re.compile(r'delete|remove|logout|approve|reject|toggle|switch|activate|clear|reset|send|purge|cancel|revoke|mark|bulk|sync|run|trigger|generate|export|download|block|convert|accept|decline|close|reopen|archive|restore|test|otp|refresh|import|fetch-rate|impersonat', re.I)
def walk(res, prefix=''):
    for p in res.url_patterns:
        if isinstance(p, URLResolver): yield from walk(p, prefix + str(p.pattern))
        elif isinstance(p, URLPattern): yield prefix + str(p.pattern), p.name
urls = sorted({'/' + p.lstrip('^').rstrip('$') for p, n in walk(get_resolver()) if '<' not in p and '(' not in p and '\\' not in p and not SKIP.search(p + str(n)) and not p.startswith('djangoadmin')})
if os.environ.get('KJ_PAGES'): urls = [u for u in urls if re.search(os.environ['KJ_PAGES'], u)]
from django.apps import apps
for model in ('naturaldiamond.NaturalDiamond', 'labgrowndiamond.LabGrownDiamond'):  # one stone on sale of each kind
    stone = apps.get_model(model).objects.filter(availability='YES', is_approved=True).order_by('-pk').values_list('product_id', flat=True).first()
    if stone: urls.append(f'/diamonds/{stone}/')
U = get_user_model().objects.filter(is_active=True)
who = [('visitor', None), ('admin', U.filter(is_superuser=True).first() or U.filter(groups__name='superadmin').first()),
       ('supplier', U.filter(userprofile__supplier__isnull=False).order_by('-userprofile__supplier__id').first()),
       ('dealer', U.filter(userprofile__dealer__isnull=False, userprofile__supplier__isnull=True).first()),
       ('staff', U.filter(staff_profile__is_active=True, is_superuser=False).exclude(groups__name='superadmin').order_by('staff_profile__pk').first()),
       ('customer', U.filter(is_staff=False, userprofile__dealer__isnull=True, userprofile__supplier__isnull=True, groups__isnull=True).first())]
only = {tuple(l.split()) for l in os.environ['ONLY'].splitlines() if l.strip()}
bad = 0
for role, user in who:
    if role != 'visitor' and user is None: print('  ', role, 'no such account'); continue
    c = Client(raise_request_exception=True, HTTP_HOST='127.0.0.1', HTTP_X_FORWARDED_PROTO='https')
    if user: c.force_login(user)
    n, slow = {}, []
    first = c.get('/dashboard/', secure=True) if user and READ_ONLY else None
    if first is not None and '/login' in first.headers.get('Location', ''): raise SystemExit(f'{role}: the sign-in does not hold')
    for u in urls:
        if only and (role, u) not in only: continue
        t = time.time()
        try: code = c.get(u, secure=True).status_code
        except Exception as e:
            code = 500; f = [x for x in traceback.extract_tb(e.__traceback__) if '/apps/' in x.filename or '/config/' in x.filename]
            print('   ERROR', role, u, type(e).__name__, (f[-1].filename.split('/apps/')[-1] + ':' + str(f[-1].lineno)) if f else '')
        if time.time() - t > 4: print('   SLOW', role, u, f'{time.time()-t:.0f}s')
        n[code // 100] = n.get(code // 100, 0) + 1; bad += code >= 500
        if time.time() - t > 4: slow.append(f'{u} {time.time()-t:.0f}s')
    print('  ', role, len(urls), 'pages |', ' '.join(f'{a}xx={b}' for a, b in sorted(n.items())), '| slow:', ', '.join(slow[:6]) or 'none')
print('PAGES_BAD', bad)
PY
}
failed() { awk '$1=="ERROR"{print $2,$3}' <<<"$1" | sort -u; }
dump() { # OUT : complete, non-locking copy of the live database
  MYSQL_PWD="$KJ_DW" nice -n 19 mysqldump --single-transaction --quick --routines --triggers --no-tablespaces -h "$KJ_DH" -P "$KJ_DP" -u "$KJ_DU" "$KJ_DN" 2>/dev/null | nice -n 19 gzip -1 > "$1" || return 1
  chmod 600 "$1"; [ "$(zcat "$1" | tail -c 200 | grep -c 'Dump completed')" = 1 ]
}
# wait for running stock uploads, then pause the background jobs
open_uploads() { "$PY" manage.py shell -c "
from datetime import timedelta
from django.apps import apps
from django.utils import timezone
print('=%d' % apps.get_model('bulkupload','BulkUploadLog').objects.filter(status='IN_PROGRESS', created_at__gt=timezone.now()-timedelta(minutes=30)).count())" 2>/dev/null | grep '^=' | tr -d =; }
start_jobs() { local a; for a in $JOBS; do pm2 restart "$a" >/dev/null || true; done; }
wait_uploads() { local i; for i in $(seq 1 "${UPLOAD_WAIT:-40}"); do [ "$(open_uploads)" = 0 ] && break; [ "$i" = 1 ] && log "waiting for running stock uploads"; sleep 15; done; return 0; }
FREE=$(df -BG --output=avail "$HOME" | tail -1 | tr -dc 0-9); [ "$FREE" -gt "${MIN_FREE_GB:-30}" ] || fail "not enough free room for the backups"

if [ "$MODE" = prepare ]; then
  D="$BK/livedb-$TS-prepare.sql.gz"; S0=$SECONDS
  dump "$D" || fail "database backup failed; nothing changed"
  log "database backup complete: $(du -h "$D" | cut -f1) in $((SECONDS-S0)) s"
  COPY="kahaan_practice_$(date -u +%Y%m%d%H%M)"
  sql "" -e "create database \`$COPY\` character set utf8mb4" 2>/dev/null || { X=$COPY; COPY=""; fail "the site's database account may not create the practice copy ($X); nothing changed"; }
  S0=$SECONDS; zcat "$D" | sql "$COPY" || fail "the backup could not be read back"
  counts "$COPY" > "$T/.c0"; log "backup read back into a practice copy in $((SECONDS-S0)) s"
  S0=$SECONDS; migrate_db "$COPY" || fail "the database updates fail on the copy of the live data"
  log "practice: updates took $((SECONDS-S0)) s"; counts "$COPY" > "$T/.c1"
  fewer "$T/.c0" "$T/.c1" 0 || fail "rows are missing after the updates"
  log "practice: nothing lost, $(wc -l < "$T/.c0") tables and $(awk '{n+=$2} END{print n}' "$T/.c0") rows compared"
  log "practice: opening the pages of the new version with the copied data"
  CHECK_DB="$COPY"; R=$(open_pages "$T") || true
  grep -v PAGES_BAD <<<"$R" || true
  NEWBAD=$(failed "$R")
  if grep -q '^PAGES_BAD' <<<"$R" && [ -n "$NEWBAD" ]; then   # a page that fails in the version of today too is no reason to stop
    OLD=$(open_pages "$LIVE" "$NEWBAD") || true
    KNOWN=$(comm -12 <(echo "$NEWBAD") <(failed "$OLD")); NEWBAD=$(comm -23 <(echo "$NEWBAD") <(failed "$OLD"))
    [ -z "$KNOWN" ] || { log "these pages fail on live today as well:"; sed 's/^/    /' <<<"$KNOWN"; }
  fi
  if grep -q '^PAGES_BAD' <<<"$R" && [ -z "$NEWBAD" ]; then
    log "practice: no page fails that works today"; echo "$NEXT $TS $PLAN" > "$BK/live-prepared"
  else log "ATTENTION: some pages failed with the copied data; look before the release"; sed 's/^/    /' <<<"$NEWBAD"; fi
  log "PREPARE DONE: live site unchanged and running ${PREV:0:8}"; exit 0
fi

if [ "$MODE" = database ]; then
  [ -n "$BRANCH" ] || fail "this step is only for one prepared branch"
  if [ "$PLAN" != 0 ]; then
  D="$BK/livedb-$TS-before-database.sql.gz"; S0=$SECONDS; dump "$D" || fail "database backup failed; nothing changed"
  log "database backup complete: $(du -h "$D" | cut -f1) in $((SECONDS-S0)) s"
  wait_uploads
  trap 'trap - ERR; start_jobs; log "STOP at line $LINENO: the old version keeps running; database backup: $(basename "$D")"; exit 1' ERR
  for a in $JOBS; do pm2 stop "$a" >/dev/null; done; log "background jobs paused"
  counts "$KJ_DN" > "$T/.c0"; S0=$SECONDS
  (cd "$T" && "$PY" manage.py migrate --plan 2>/dev/null | grep -E "^ +(Delete|Remove|Rename) " | head -5) > "$T/.takes" || true
  [ ! -s "$T/.takes" ] || { cat "$T/.takes"; log "an update takes something away"; false; }
  migrate_db "$KJ_DN" || { log "database updates failed"; false; }
  log "updates took $((SECONDS-S0)) s"
  start_jobs; log "background jobs of the old version run again"
  counts "$KJ_DN" > "$T/.c1"; fewer "$T/.c0" "$T/.c1" 5 || { log "rows are missing"; false; }
  healthy || { log "the old version does not answer"; false; }
  for u in / /natural-diamonds/ /labgrown-diamonds/ /login/; do c=$(code_of "$u"); echo "  old version $u $c"; case "$c" in 5*|000) false;; esac; done
  trap 'log "STOP: command failed at line $LINENO"' ERR
  else log "the database is up to date already; only the page check runs"; fi
  CHECK_DB="$KJ_DN"; READ_ONLY=1
  CHECK_PAGES='^/($|natural-diamonds|labgrown-diamonds|lab-grown-diamonds|add-bulk|add-single|bulk-uploads|field-mapping|cart|wishlist|checkout|e-bid|availability|stock-performance|supplier-dashboard|dashboard/?$|dashboard/(availability|my-)|supplier/|kahaanadmin/(schedulers|stock-freshness|natural-diamonds|lab-?grown-diamonds|new-(natural|labgrown)|settings/inventory|mail-settings|email-(formats|logs)|e-bids|suppliers?/?$|manual-stock|dashboard|orders|staff|my-(daily-report|suppliers|leave)|settings/access|notifications)|(subadmin|superadmin)-dashboard|subadmin/|notifications)'
  log "opening the changed pages of the new version with the live data, read only"
  R=$(open_pages "$T") || true
  grep -v PAGES_BAD <<<"$R" || true
  grep -q '^PAGES_BAD' <<<"$R" || { tail -12 "$T/.pages"; fail "the page check did not finish; the old version keeps running"; }
  LOOK=$(awk '$1=="ERROR"||$1=="SLOW"{print $2,$3}' <<<"$R" | sort -u); NEWBAD=$(failed "$R")
  if [ -n "$LOOK" ]; then
    log "the same pages in the version of today:"; OLD=$(open_pages "$LIVE" "$LOOK") || true; grep -E "ERROR|SLOW" <<<"$OLD" || echo "   none of them fails or is slow"
    KNOWN=$(comm -12 <(echo "$NEWBAD") <(failed "$OLD")); NEWBAD=$(comm -23 <(echo "$NEWBAD") <(failed "$OLD"))
    [ -z "$KNOWN" ] || { log "these pages fail in this check with the version of today as well:"; sed 's/^/    /' <<<"$KNOWN"; }
  fi
  if [ -z "$NEWBAD" ]; then log "check: no page fails that works today"; echo "$NEXT $TS 0" > "$BK/live-prepared"
  else log "ATTENTION: some pages fail with the live data; look before the release"; sed 's/^/    /' <<<"$NEWBAD"; fi
  log "DATABASE DONE: live still runs ${PREV:0:8}"; exit 0
fi

# ---------------------------------------------------------------- the release
read -r P_SHA P_TS P_PLAN < "$BK/live-prepared" 2>/dev/null || fail "run the prepare step first"
[ "$P_SHA" = "$NEXT" ] || fail "the prepare step was done for another version"
sums() { sha256sum .env | cut -d' ' -f1; }
D="$BK/livedb-$TS-before-release.sql.gz"; dump "$D" || fail "database backup failed; nothing changed"
C="$BK/livecode-$TS.tgz"
{ git ls-files -- . ':(exclude)media'; git diff --name-only --diff-filter=A "$PREV" "$NEXT"; echo .env; } | sort -u | while read -r f; do [ -f "$f" ] && echo "$f"; done | tar -czf "$C" -T - || fail "code backup failed; nothing changed"
cp -p .env "$BK/liveenv-$TS.bak"; [ -f staticfiles/staticfiles.json ] && cp -p staticfiles/staticfiles.json "$BK/livestaticmanifest-$TS.json"
chmod 600 "$BK"/live*; ENV0=$(sums)
log "backups saved: database $(du -h "$D" | cut -f1), code $(du -h "$C" | cut -f1), settings"

wait_uploads
SWITCHED=no
rollback() {
  trap - ERR; set +e; cd "$LIVE"
  log "GOING BACK to ${PREV:0:8}"
  if [ "$SWITCHED" = yes ]; then
    G reset -q --hard "$PREV"; tar -xzf "$C" -C "$LIVE" .env.example 2>/dev/null; cp -p "$BK/liveenv-$TS.bak" .env; [ -n "$BRANCH" ] || rm -f gunicorn-local.py
    [ -f "$BK/livestaticmanifest-$TS.json" ] && cp -p "$BK/livestaticmanifest-$TS.json" staticfiles/staticfiles.json
    drop_page_cache; pm2 restart "$WEB" >/dev/null
  fi
  start_jobs; healthy && log "old version is running again; database backup: $(basename "$D")" || log "OLD VERSION ALSO UNHEALTHY - look at the server now"
  exit 1
}
# old cached page data goes; signed-in visitors stay signed in (their entries are kept)
drop_page_cache() { "$PY" manage.py shell 2>/dev/null <<'PY' || true
from django.core.cache import cache
try:
    r = cache.client.get_client(write=True); prefix = cache.client._backend.key_prefix if hasattr(cache.client, '_backend') else 'kahaan'
    kept = gone = 0; batch = []
    for key in r.scan_iter(match=f'{prefix}:*', count=1000):
        if b'contrib.sessions' in key: kept += 1; continue
        batch.append(key)
        if len(batch) >= 500: gone += r.delete(*batch); batch = []
    if batch: gone += r.delete(*batch)
    print(f'  old cached data removed: {gone}, sign-ins kept: {kept}')
except AttributeError: print('  no shared cache here')
PY
}
trap rollback ERR
for a in $JOBS; do pm2 stop "$a" >/dev/null; done; log "background jobs paused"
counts "$KJ_DN" > "$T/.c0"
S0=$SECONDS; migrate_db "$KJ_DN" || { log "database updates failed"; false; }
log "updates took $((SECONDS-S0)) s"

# this server keeps its own address, number of workers and time limits
{ echo "# settings of this server (kept outside git)"; for k in bind workers timeout graceful_timeout; do v=$(val "$k"); [ -n "$v" ] && echo "$k = $v"; done; } > "$T/.gl"
SWITCHED=yes
umask 022
if [ -n "$BRANCH" ]; then
  G merge -q --ff-only "$NEXT"     # only the files of this branch change; settings, workers and address stay as they are
else
  git ls-files --error-unmatch .env >/dev/null 2>&1 && G rm -q --cached .env     # the settings file leaves git but stays on disk
  cp "$T/.gl" gunicorn-local.py
  G reset -q --hard "$NEXT"
fi
[ -s .env ] && [ "$(sums)" = "$ENV0" ] || { cp -p "$BK/liveenv-$TS.bak" .env; [ "$(sums)" = "$ENV0" ]; }
log "code now at $(git rev-parse --short HEAD); server settings unchanged"

CH=$(git diff --name-only "$PREV" "$NEXT" -- static | sed 's#^static/##')
for f in $CH; do if [ -f "static/$f" ]; then mkdir -p "staticfiles/$(dirname "$f")"; cp -p "static/$f" "staticfiles/$f"; fi; done
[ -f staticfiles/staticfiles.json ] && CH="$CH" "$PY" - <<'PY'
import json, os
p='staticfiles/staticfiles.json'; d=json.load(open(p)); n=0
for k in os.environ['CH'].split(): n += d.get('paths',{}).pop(k, None) is not None
json.dump(d, open(p,'w')); print(f'  file list: {n} old entries dropped')
PY
"$PY" manage.py shell 2>/dev/null <<'PY' | grep '^  hashed' || log "hashed copies could not be made"
import filecmp, os, shutil
from django.contrib.staticfiles.storage import staticfiles_storage as st
new = have = 0
for d, _, names in os.walk('static'):
    for n in names:
        rel = os.path.relpath(os.path.join(d, n), 'static').replace(os.sep, '/')
        if rel in getattr(st, 'hashed_files', {}): continue
        if not st.exists(rel) or not filecmp.cmp(os.path.join(d, n), st.path(rel), shallow=False):
            os.makedirs(os.path.dirname(st.path(rel)), exist_ok=True); shutil.copy2(os.path.join(d, n), st.path(rel))
        target = st.path(st.hashed_name(rel))
        if os.path.exists(target): have += 1
        else: shutil.copy2(st.path(rel), target); new += 1
print('  hashed copies: %d made, %d already there' % (new, have))
PY
find staticfiles -type d ! -perm -o=rx -exec chmod go+rx {} +; find staticfiles -type f ! -perm -o=r -exec chmod go+r {} +

drop_page_cache
S0=$SECONDS; pm2 restart "$WEB" >/dev/null; sleep 5
healthy || { log "the new version does not answer"; false; }
log "new version answers after $((SECONDS-S0)) s"
counts "$KJ_DN" > "$T/.c1"; fewer "$T/.c0" "$T/.c1" 5 || { log "rows are missing"; false; }   # visitors may delete a few rows meanwhile
bad=0
for u in / /diamonds/ /lab-grown-diamonds/ /jewellery/ /blogs/ /login/ /register/ /contact-us/ /about-us/ /sitemap.xml /robots.txt; do c=$(code_of "$u"); echo "  $u $c"; case "$c" in 5*|000) bad=$((bad+1));; esac; done
HTML=$(curl -s -m 40 -H "Host: $SITE" -H 'X-Forwarded-Proto: https' "http://127.0.0.1:${PORT}/" || true)
n=0; for f in $(grep -oE "(src|href)=[\"']/static/[^\"'?#]+" <<<"$HTML" | sed -E 's/^[a-z]+=.//' | sort -u); do n=$((n+1)); c=$(code_of "$f"); [ "$c" = 200 ] || { echo "  $f $c"; bad=$((bad+1)); }; done
log "home page files checked: $n, problems: $bad"; if [ "$bad" != 0 ] || [ "$n" -le 10 ]; then false; fi
trap - ERR
start_jobs; sleep 20
apps jobs | while read -r a; do pm2 jlist | python3 -c "
import json,sys
print('  ', *[(p['name'], p['pm2_env']['status']) for p in json.load(sys.stdin) if p['name']==sys.argv[1]][0])" "$a"; done
rm -f "$BK/live-prepared"
log "RELEASE DONE: live runs $(git rev-parse --short HEAD); backups: $(basename "$D"), $(basename "$C")"
