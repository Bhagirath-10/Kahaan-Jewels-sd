#!/usr/bin/env bash
# DEVELOPMENT server only: switch on safe e-mail delivery (WhatsApp settings are not read or changed).
#   dev_messaging_switch.sh look|on
# Never prints a value: names and yes/no only.
set -uo pipefail
MODE="${1:?look or on}"
DEV=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
[ -d "$DEV/.git" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$DEV"
MODE="$MODE" python3 - <<'PY'
import os, re, shutil, sys, time
mode=os.environ['MODE']
if mode!='on': print('DONE look only'); sys.exit()
if not os.path.isfile('apps/mails_notifications/dev_backend.py'): print('STOP: the safety gate is not deployed'); sys.exit(1)
bk=os.path.expanduser('~/kj-backups/devenv-before-messaging-'+time.strftime('%Y%m%d-%H%M%S')+'.bak'); shutil.copy2('.env', bk); os.chmod(bk, 0o600)
new={'EMAIL_BACKEND':'apps.mails_notifications.dev_backend.DevEmailBackend','DEV_EMAIL_DAILY_LIMIT':'200'}
out=[]; seen=set()
for line in open('.env', errors='replace').read().split('\n'):
    m=re.match(r'\s*([A-Z_]+)\s*=', line)
    if m and m.group(1) in new:
        if m.group(1) in seen: continue
        seen.add(m.group(1)); line=f'{m.group(1)}={new[m.group(1)]}'
    out.append(line)
out+= [f'{k}={v}' for k,v in new.items() if k not in seen]
st=os.stat('.env'); open('.env','w').write('\n'.join(out).rstrip('\n')+'\n'); os.chmod('.env', st.st_mode)
print('settings written (names):', sorted(new)); print('DONE written')
PY
[ $? = 0 ] || exit 1
[ "$MODE" = on ] || exit 0
APP=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['name'] for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
pm2 restart "$APP" >/dev/null && sleep 6; pm2 jlist | python3 -c "
import json,sys
print('app status', [p['pm2_env']['status'] for p in json.load(sys.stdin) if p['name'].endswith('-dev')])"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
"$PY" manage.py shell 2>/dev/null <<'PY'
from django.conf import settings as s
from django.core.mail import get_connection
print('mail backend', s.EMAIL_BACKEND.split('.')[-1])
try:
    c=get_connection(); c.open(); print('mail server login: OK (no message sent)'); c.close()
except Exception as e: print('mail server login FAILED:', type(e).__name__)
PY
