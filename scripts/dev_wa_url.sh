#!/usr/bin/env bash
# DEVELOPMENT only: set the WhatsApp provider address (public address, no secret) and restart the dev app.
set -uo pipefail
read -r APP DEV < <(pm2 jlist | python3 -c "
import json,sys
print(*next(((p['name'],p['pm2_env'].get('pm_cwd','')) for p in json.load(sys.stdin) if p['name'].endswith('-dev')),('','')))")
[ -n "$DEV" ] && [ -f "$DEV/apps/mails_notifications/dev_backend.py" ] || { echo "STOP: development folder or safety gate not found"; exit 1; }
cd "$DEV"; umask 077; cp -p .env "$HOME/kj-backups/devenv-before-waurl-$(date -u +%Y%m%d-%H%M%S).bak"
python3 - <<'PY'
import re
s=open('.env',errors='replace').read()
s,n=re.subn(r'(?m)^\s*WHATSAPP_API_URL\s*=.*$','WHATSAPP_API_URL=https://wa2.officialapis.com/api/external-api-bridge/v3/send-template',s)
assert n==1,n
open('.env','w').write(s); print('address set')
PY
[ $? = 0 ] || exit 1
pm2 restart "$APP" >/dev/null && sleep 6; pm2 jlist | python3 -c "
import json,sys
print('app status', [p['pm2_env']['status'] for p in json.load(sys.stdin) if p['name'].endswith('-dev')])"; echo DONE
