#!/usr/bin/env bash
# READ-ONLY: what has to be known before a release to the live folder. Changes nothing.
# Values of settings are never printed, only their names.   report_live_preflight.sh LIVE_APP_DIR
set -uo pipefail
LIVE="${1:?APP_DIR}"; cd "$LIVE" || exit 1
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$PWD/$c" && break; done
G() { git -c core.fileMode=false "$@"; }
echo "## Code"
echo "HEAD $(git rev-parse --short HEAD) | branch $(git branch --show-current || true)"
echo "edited tracked files (names):"; G diff --name-only | grep -v __pycache__ | head -20 | sed 's/^/  /'
echo "settings file in git: $(git ls-files .env | wc -l) | local server settings file: $([ -f gunicorn-local.py ] && echo yes || echo no)"
echo "untracked, top level: $(git ls-files --others --exclude-standard --directory | head -25 | tr '\n' ' ')"
echo "ignored, top level: $(git ls-files --others --ignored --exclude-standard --directory | grep -v __pycache__ | head -25 | tr '\n' ' ')"
echo; echo "## Settings"
DEV=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
keys() { grep -oE '^[A-Z][A-Z0-9_]+=' "$1" | tr -d = | sort -u; }
echo "names only in development: $(comm -13 <(keys .env) <(keys "$DEV/.env") | tr '\n' ' ')"
echo "names only in live: $(comm -23 <(keys .env) <(keys "$DEV/.env") | tr '\n' ' ')"
"$PY" manage.py shell -c "
from django.conf import settings as s
import os
print('=production mode, debug off, own database:', 'as expected' if (not s.DEBUG and os.getenv('DJANGO_ENVIRONMENT')=='prod' and 'mysql' in s.DATABASES['default']['ENGINE']) else 'NOT as expected')
print('=one-time code shortcut:', 'off' if not os.getenv('OTP_DEV_BYPASS') else 'SET - check')" 2>/dev/null | grep '^=' | sed 's/^=//'
echo; echo "## Processes started from this folder"
pm2 jlist 2>/dev/null | python3 -c "
import json,sys,os
for p in json.load(sys.stdin):
    e=p['pm2_env']; d=os.path.realpath(e.get('pm_cwd','') or '/')
    print('  ', p['name'], '|', 'LIVE' if d==os.path.realpath(sys.argv[1]) else 'other', '|', e.get('status'), '| restarts', e.get('restart_time'), '|', os.path.basename(e.get('pm_exec_path','')), ' '.join(map(str,e.get('args') or []))[:80], '| memory', p['monit']['memory']//1048576, 'MB')" "$LIVE"
echo; echo "## Web server"
PORT=$(grep -E "^\s*bind\s*=" gunicorn-cfg.py | head -1 | sed -E "s/.*:([0-9]+).*/\1/"); echo "port $PORT"
for f in $(grep -rlE "[:/]${PORT}([^0-9]|$)" /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null); do grep -nE "server_name|location|alias|root |client_max_body_size|proxy_read_timeout" "$f" | sed 's/^/  /' | head -40; done
echo; echo "## Room"
df -h / /home "$HOME" 2>/dev/null | sort -u; echo "backups kept: $(ls -1 "$HOME"/kj-backups 2>/dev/null | wc -l) files, $(du -sh "$HOME/kj-backups" 2>/dev/null | cut -f1)"; free -m | sed -n 1,3p; uptime
echo "code folder: $(nice -n 19 du -sh --exclude=media . 2>/dev/null | cut -f1) without media, media $(nice -n 19 du -sh media 2>/dev/null | cut -f1)"
echo; echo "## Database"
nice -n 15 "$PY" manage.py shell 2>/dev/null <<'PY' | grep '^=' | sed 's/^=//'
from django.db import connection as c
k=c.cursor()
def q(s): k.execute(s); return k.fetchall()
print('=version', q('select version()')[0][0], '| max packet', q("show variables like 'max_allowed_packet'")[0][1], '| mode', q('select @@sql_mode')[0][0][:120])
print('=size MB', q('select round(sum(data_length+index_length)/1048576) from information_schema.tables where table_schema=database()')[0][0])
for r in q('select table_name, table_rows, round((data_length+index_length)/1048576), table_collation from information_schema.tables where table_schema=database() order by data_length+index_length desc limit 14'): print('=  ', *r)
print('=collations', q('select table_collation,count(*) from information_schema.tables where table_schema=database() group by 1'))
print('=updates recorded', q('select count(*) from django_migrations')[0][0])
print('=long running now', len([r for r in q('show full processlist') if r[5] and r[5]>30 and r[4]!='Sleep']))
from django.contrib.auth import get_user_model
U=get_user_model(); print('=accounts', U.objects.count())
PY
echo; echo "## Visitors per hour, India time (last two log files)"
for f in $(ls -t /var/log/nginx/*access.log /var/log/nginx/*access.log.1 2>/dev/null | head -4); do
  echo "  $(basename "$f"): $(nice -n 19 awk '{split($4,a,":"); h[a[2]]++} END{for(i=0;i<24;i++){k=sprintf("%02d",i); printf "%s=%d ",k,h[k]}}' "$f")"; done
echo "  server clock: $(date '+%H:%M %Z')"
echo "LIVE PREFLIGHT DONE"
