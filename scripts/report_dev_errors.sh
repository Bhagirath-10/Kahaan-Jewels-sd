#!/usr/bin/env bash
# READ-ONLY: the most recent Python errors of the DEVELOPMENT app (PM2 app ending in "-dev"):
# for each traceback, the time, the last app frames and the exception line (values masked).
set -uo pipefail
ERRLOG=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_err_log_path','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
OUTLOG=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_out_log_path','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
for L in "$ERRLOG" "$OUTLOG"; do
  [ -f "$L" ] || continue
  echo "## $(basename "$L") — last 12 tracebacks"
  tail -n 20000 "$L" | python3 -c "
import sys,re
lines=sys.stdin.read().splitlines()
blocks=[]; cur=None
for ln in lines:
    if 'Traceback (most recent call last)' in ln:
        cur={'start':ln[:40],'frames':[],'exc':''}; blocks.append(cur); continue
    if cur is None: continue
    s=re.sub(r'^\S+ \S+ \+\d\d:\d\d: ','',ln)
    if s.strip().startswith('File \"'):
        cur['frames'].append(s.strip())
    elif cur['frames'] and not s.startswith(' ') and re.match(r'^[A-Za-z_.]+(Error|Exception|DoesNotExist|Warning)?[:\s]',s.strip()):
        if not cur['exc']: cur['exc']=s.strip()
for b in blocks[-12:]:
    app=[f for f in b['frames'] if '/apps/' in f or '/config/' in f][-3:]
    exc=re.sub(r\"(key|token|password|secret)=[^ &']+\",r'\1=***',b['exc'],flags=re.I)[:250]
    print('-', b['start']); [print('   ', re.sub(r'.*/(apps|config)/', r'\1/', f)[:200]) for f in app]; print('   =>', exc)
"
done
