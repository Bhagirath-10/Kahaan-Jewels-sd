#!/usr/bin/env bash
# DEVELOPMENT server only: look at, or switch on, e-mail and WhatsApp delivery.
#   dev_messaging_switch.sh look|on
# WhatsApp settings come only from the development folder's own earlier settings files.
# Never prints a value: names and yes/no only.
set -uo pipefail
MODE="${1:?look or on}"
DEV=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
[ -d "$DEV/.git" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$DEV"
MODE="$MODE" python3 - <<'PY'
import glob, os, re, shutil, sys, time
mode=os.environ['MODE']
def read(p):
    d={}
    for line in open(p, errors='replace'):
        m=re.match(r'\s*(#?)\s*([A-Z_]+)\s*=(.*)', line)
        if m and (not m.group(1) or m.group(2).startswith('WHATSAPP')):
            v=m.group(3).strip().strip('"\'')
            if v: d.setdefault(m.group(2), v)
    return d
files=sorted(set(glob.glob('.env?*')+glob.glob(os.path.expanduser('~/kj-backups/devenv-*'))), key=os.path.getmtime, reverse=True)
files=[f for f in files if os.path.isfile(f) and not f.endswith('.example')]
src=None
for f in ['.env']+files:
    d=read(f); url=d.get('WHATSAPP_API_URL','')
    k=bool(d.get('WHATSAPP_SECURITY_KEY') or d.get('WHATSAPP_API_KEY'))
    print('settings file', os.path.basename(f), time.strftime('%d %b %H:%M', time.localtime(os.path.getmtime(f))), '| WhatsApp key present', k, '| provider address', 'officialapis.com' in url, '| mail', d.get('EMAIL_BACKEND','-').split('.')[-1])
    if k and not src: src=f
print('own WhatsApp key available:', bool(src))
if mode!='on': print('DONE look only'); sys.exit()
if not os.path.isfile('apps/mails_notifications/dev_backend.py'): print('STOP: the safety gate is not deployed'); sys.exit(1)
bk=os.path.expanduser('~/kj-backups/devenv-before-messaging-'+time.strftime('%Y%m%d-%H%M%S')+'.bak'); shutil.copy2('.env', bk); os.chmod(bk, 0o600)
new={'EMAIL_BACKEND':'apps.mails_notifications.dev_backend.DevEmailBackend','DEV_EMAIL_DAILY_LIMIT':'200'}
if src:
    d=read(src)
    new['WHATSAPP_SECURITY_KEY']=d.get('WHATSAPP_SECURITY_KEY') or d['WHATSAPP_API_KEY']
    u=d.get('WHATSAPP_API_URL','')
    new['WHATSAPP_API_URL']=u if 'officialapis.com' in u else 'https://wa2.officialapis.com/api/external-api-bridge/send-template-v2'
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
print('mail backend', s.EMAIL_BACKEND.split('.')[-1], '| WhatsApp key set', bool(s.WHATSAPP_SECURITY_KEY), '| provider address', 'officialapis.com' in s.WHATSAPP_API_URL)
try:
    c=get_connection(); c.open(); print('mail server login: OK (no message sent)'); c.close()
except Exception as e: print('mail server login FAILED:', type(e).__name__)
PY
