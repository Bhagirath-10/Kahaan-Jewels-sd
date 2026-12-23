#!/usr/bin/env bash
# DEVELOPMENT only: save the WhatsApp key the owner supplied (it arrives encrypted; never printed).
set -uo pipefail
K="$HOME/kj-ops/contact.key"; umask 077
DEV=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
LIVE=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('_production')),''))")
[ -d "$DEV/.git" ] && [ "$(realpath "$DEV")" != "$(realpath "$LIVE")" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$DEV"; [ -f apps/mails_notifications/dev_backend.py ] || { echo "STOP: safety gate missing"; exit 1; }
V=$(printf %s "$1" | base64 -d | openssl pkeyutl -decrypt -inkey "$K" -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 2>/dev/null) || { echo "STOP: could not read the key"; exit 1; }
rm -f "$K"
V="$V" python3 - <<'PY' || exit 1
import os, re, shutil, sys, time
v=os.environ['V']
if not re.fullmatch(r'[A-Za-z0-9_\-.]{20,200}', v): print('STOP: unexpected key format'); sys.exit(1)
bk=os.path.expanduser('~/kj-backups/devenv-before-wa-'+time.strftime('%Y%m%d-%H%M%S')+'.bak'); shutil.copy2('.env', bk); os.chmod(bk, 0o600)
new={'WHATSAPP_SECURITY_KEY':v,'WHATSAPP_API_URL':'https://wa2.officialapis.com/api/external-api-bridge/send-template-v2'}
out=[]; seen=set()
for line in open('.env', errors='replace').read().split('\n'):
    m=re.match(r'\s*([A-Z_]+)\s*=', line)
    if m and m.group(1) in new:
        if m.group(1) in seen: continue
        seen.add(m.group(1)); line=f'{m.group(1)}={new[m.group(1)]}'
    out.append(line)
out+=[f'{k}={x}' for k,x in new.items() if k not in seen]
st=os.stat('.env'); open('.env','w').write('\n'.join(out).rstrip('\n')+'\n'); os.chmod('.env', st.st_mode)
print('settings written (names):', sorted(new))
PY
APP=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['name'] for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
pm2 restart "$APP" >/dev/null && sleep 6
pm2 jlist | python3 -c "
import json,sys
print('app status', [p['pm2_env']['status'] for p in json.load(sys.stdin) if p['name'].endswith('-dev')])"
echo DONE
