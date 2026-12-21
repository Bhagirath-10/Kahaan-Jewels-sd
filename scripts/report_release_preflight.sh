#!/usr/bin/env bash
# READ-ONLY release preflight for the DEVELOPMENT folder (found from the PM2 app ending in "-dev").
# Checks, without changing the running site, whether the "dev" branch can run there:
#   - which python / package versions the dev and live folders use (and whether they share them)
#   - whether dev and live use different databases (names compared, values never printed)
#   - a temporary copy of origin/dev in /tmp: "manage.py check" and "migrate --plan" (read-only)
#   - which static files the release changes, and how nginx serves static files
# Usage: report_release_preflight.sh LIVE_APP_DIR
set -uo pipefail
LIVE="${1:?APP_DIR}"
DEV=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys
for p in json.load(sys.stdin):
    if p['name'].endswith('-dev'): print(p['pm2_env'].get('pm_cwd','')); break")
[ -d "$DEV/.git" ] || { echo "development folder not found"; exit 1; }
pyof() { local d="$1" PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$d/$c" ] && PY="$d/$c" && break; done; echo "$PY"; }
PYD=$(pyof "$DEV"); PYL=$(pyof "$LIVE")
echo "## Python"
echo "dev python:  $PYD -> $(readlink -f "$(command -v "$PYD" || echo "$PYD")")"
echo "live python: $PYL -> $(readlink -f "$(command -v "$PYL" || echo "$PYL")")"
[ "$(readlink -f "$(command -v "$PYD" || echo "$PYD")")" = "$(readlink -f "$(command -v "$PYL" || echo "$PYL")")" ] && echo "SHARED python between dev and live: package installs would affect live" || echo "separate python environments"
echo "packages (dev python):"
"$PYD" - <<'PY'
import importlib
for m in ['django','requests','urllib3','pandas','openpyxl','celery','redis','PIL','weasyprint','xlrd','reportlab']:
    try:
        mod=importlib.import_module(m); print(f"  {m} {getattr(mod,'__version__','?')}")
    except Exception as e: print(f"  {m} MISSING ({type(e).__name__})")
PY

echo; echo "## Databases (names compared only)"
dbid() { (cd "$1" && "$2" manage.py shell -c "
from django.conf import settings as s; d=s.DATABASES['default']; import hashlib
print(hashlib.sha256(f\"{d.get('HOST')}|{d.get('PORT')}|{d['NAME']}\".encode()).hexdigest()[:12], d['ENGINE'].split('.')[-1], d['NAME'])" 2>/dev/null | tail -1); }
D1=$(dbid "$DEV" "$PYD"); D2=$(dbid "$LIVE" "$PYL")
echo "dev db:  $D1"; echo "live db: $D2"
[ -n "$D1" ] && [ "${D1%% *}" = "${D2%% *}" ] && echo "DANGER: dev and live use the SAME database" || echo "dev and live databases are different"

echo; echo "## Development folder"
cd "$DEV"
git fetch -q origin dev
echo "HEAD $(git rev-parse --short HEAD); origin/dev $(git rev-parse --short origin/dev)"
echo "edited tracked files: $(git -c core.fileMode=false diff --name-only | grep -v __pycache__ | wc -l)"
git -c core.fileMode=false diff --name-only | grep -v __pycache__ | head -10 | sed 's/^/  /'
echo "untracked (top level): $(git ls-files --others --exclude-standard --directory | head -15 | tr '\n' ' ')"
echo "files changed by the release: $(git diff --name-only HEAD origin/dev | wc -l)"
echo "static files changed by the release:"; git diff --name-only HEAD origin/dev -- static | sed 's/^/  /'
echo "staticfiles tracked in git: $(git ls-files staticfiles | wc -l) files"
echo "STATIC settings:"; "$PYD" manage.py shell -c "from django.conf import settings as s; print(' STATIC_ROOT', s.STATIC_ROOT); print(' STATICFILES_DIRS', s.STATICFILES_DIRS); print(' DEBUG', s.DEBUG)" 2>/dev/null
PORT=$(grep -E "^\s*bind\s*=" gunicorn-cfg.py | head -1 | sed -E "s/.*:([0-9]+).*/\1/"); echo "gunicorn port: $PORT; gunicorn-local.py: $([ -f gunicorn-local.py ] && echo yes || echo no)"
NG=$(grep -rlE "127\.0\.0\.1:${PORT}|localhost:${PORT}" /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null | head -1)
echo "nginx file for dev: ${NG:-none}"; [ -n "$NG" ] && grep -nE "server_name|location /static|location /media|alias|root" "$NG" | sed 's/^/  /'
echo ".env keys (names only) relevant to the release:"; grep -oE "^(DJANGO_[A-Z_]+|EMAIL_TIMEOUT|KJ_MONITOR_[A-Z_]+|TRUSTED_PROXY_IPS|CSP_[A-Z_]+|RAZORPAY_[A-Z_]+|DEBUG)" .env 2>/dev/null | sed 's/^/  /'

echo; echo "## Trial of origin/dev in a temporary folder (read-only)"
T=$(mktemp -d /tmp/kj-preflight-XXXX)
git worktree add -q --detach "$T" origin/dev && {
  ln -s "$DEV/.env" "$T/.env"
  [ -d "$DEV/media" ] && ln -s "$DEV/media" "$T/media"
  cd "$T"
  echo "manage.py check:"; nice -n 10 "$PYD" manage.py check 2>&1 | tail -15 | sed 's/^/  /'
  echo "migrations to apply (migrate --plan):"; nice -n 10 "$PYD" manage.py migrate --plan 2>&1 | grep -vE "^Planned operations" | grep -E "^\s*[a-z_]+\.[0-9]{4}|Error|error|Conflict|No planned" | cut -c1-140 | sed 's/^/  /' | head -60
  echo "import test of changed python modules:"
  git diff --name-only "$(cd "$DEV" && git rev-parse HEAD)" HEAD -- 'apps/*.py' 'config/*.py' | grep -vE "/migrations/|/tests?/" | sed 's/\.py$//;s#/#.#g' > /tmp/kj-mods.txt
  nice -n 10 "$PYD" manage.py shell -c "
import importlib
bad=0
for m in open('/tmp/kj-mods.txt').read().split():
    try: importlib.import_module(m)
    except Exception as e: bad+=1; print('  FAILED', m, type(e).__name__, str(e)[:150])
print('  modules checked:', len(open('/tmp/kj-mods.txt').read().split()), 'failed:', bad)" 2>&1 | tail -25
  cd "$DEV"
}
git worktree remove --force "$T" 2>/dev/null; rm -rf "$T" /tmp/kj-mods.txt; git worktree prune

echo; echo "## Shared services between dev and live (values compared, never printed)"
cfg() { (cd "$1" && REDIS_HOST_PROBE=1 "$2" manage.py shell -c "
from django.conf import settings as s; import hashlib
h=lambda v: hashlib.sha256(str(v).encode()).hexdigest()[:10]
c=s.CACHES['default']
print('cache', c['BACKEND'].split('.')[-1], h(c.get('LOCATION')), 'prefix', c.get('KEY_PREFIX') or (c.get('OPTIONS') or {}).get('KEY_PREFIX'))
print('broker', h(getattr(s,'CELERY_BROKER_URL','')))
print('celery_eager', getattr(s,'CELERY_TASK_ALWAYS_EAGER',False))" 2>/dev/null | tail -3); }
echo "dev:";  cfg "$DEV" "$PYD" | sed 's/^/  /'
echo "live:"; cfg "$LIVE" "$PYL" | sed 's/^/  /'
echo "DJANGO_ENVIRONMENT dev: $(grep -E '^DJANGO_ENVIRONMENT=' "$DEV/.env" | cut -d= -f2- | tr -d "\"' ")  live: $(grep -E '^DJANGO_ENVIRONMENT=' "$LIVE/.env" | cut -d= -f2- | tr -d "\"' ")"
echo "redis/celery/cache keys present in .env (names only) dev: $(grep -oE '^(REDIS_[A-Z_]+|CELERY_[A-Z_]+|CACHE_[A-Z_]+)' "$DEV/.env" | tr '\n' ' ') live: $(grep -oE '^(REDIS_[A-Z_]+|CELERY_[A-Z_]+|CACHE_[A-Z_]+)' "$LIVE/.env" | tr '\n' ' ')"
echo "celery / scheduler workers and the folder they run from:"
pm2 jlist 2>/dev/null | python3 -c "
import json,sys
for p in json.load(sys.stdin):
    e=p['pm2_env']; a=' '.join(map(str,e.get('args') or []))
    if 'celery' in a or 'celery' in p['name'] or 'scheduler' in p['name'] or 'apscheduler' in a: print('  ', p['name'], '| cwd', e.get('pm_cwd'))"

echo; echo "## Development site errors since the last release"
DEVAPP=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys
print(next((p['name'] for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
ERRLOG=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_err_log_path','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
SINCE=$(cd "$DEV" && git log -1 --format=%cI HEAD)
echo "app $DEVAPP | restarts $(pm2 jlist | python3 -c "import json,sys; print(next((p['pm2_env'].get('restart_time') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")"
if [ -f "$ERRLOG" ]; then
  echo "last 3000 lines of the error log: Traceback $(tail -n 3000 "$ERRLOG" | grep -c Traceback), ERROR $(tail -n 3000 "$ERRLOG" | grep -c ' ERROR ')"
  echo "most frequent error lines (last 3000 lines, numbers/ids masked):"
  tail -n 3000 "$ERRLOG" | grep -E "Error|ERROR|Exception" | sed -E 's/[0-9]{3,}/N/g; s/(key|token|password|secret)=[^ &]+/\1=***/Ig' | cut -c1-200 | sort | uniq -c | sort -rn | head -15
fi
(cd "$DEV" && "$PYD" manage.py shell -c "
from apps.monitoring.models import ErrorGroup
from django.utils import timezone; from datetime import timedelta
qs=ErrorGroup.objects.filter(last_seen__gte=timezone.now()-timedelta(hours=6))
print('error monitor, last 6 hours:', qs.count(), 'groups')
for g in qs.order_by('-count')[:15]: print('  ', g.count, g.kind, g.status_code, g.route[:70], 'first', g.first_seen.strftime('%H:%M'), 'last', g.last_seen.strftime('%H:%M'), '|', ' / '.join([l.strip() for l in g.traceback.strip().splitlines()[-3:]])[:300].replace('\"', ''))" 2>&1 | tail -20)
echo "PREFLIGHT DONE"
