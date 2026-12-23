#!/usr/bin/env bash
# READ-ONLY: Python errors of the live processes, grouped by kind and place, with counts and times
# (e-mails, long numbers and keys masked), and the answers of the web server by status. Changes nothing.
set -uo pipefail
pm2 jlist 2>/dev/null | python3 -c "
import json,sys
for p in json.load(sys.stdin):
    if not p['name'].endswith('-dev'):
        for k in ('pm_err_log_path','pm_out_log_path'):
            print(p['name'].split('_')[-1], p['pm2_env'].get(k,''))
        print('site', p['pm2_env'].get('pm_cwd','')+'/logs/errors.log')" | sort -u | while read -r NAME L; do
  [ -f "$L" ] || continue
  echo "## $NAME $(basename "$L")"
  tail -n 60000 "$L" | nice -n 19 python3 -c "
import re,sys
def mask(s):
    s=re.sub(r'[\w.+-]+@[\w.-]+','<mail>',s); s=re.sub(r'\d{6,}','<number>',s)
    return re.sub(r\"(?i)(key|token|password|secret|signature)([=:]\s*)[^ &',]+\",r'\1\2***',s)
groups={}; cur=None
def close(b):
    if not b or not b['exc'] or 'DisallowedHost' in b['exc']: return
    app=[f for f in b['frames'] if '/apps/' in f or '/config/' in f or '/templates/' in f][-2:]
    key=(b['exc'][:110],tuple(app)); g=groups.setdefault(key,[0,b['at'],b['at'],b['req']]); g[0]+=1; g[2]=b['at']
last=''; req=''
for ln in sys.stdin:
    ln=ln.rstrip('\n'); m=re.match(r'^(\d{4}-\d\d-\d\d[T ]\d\d:\d\d)',ln)
    if m: last=m.group(1)
    r=re.search(r'(Internal Server Error|Bad Request|ERROR[^/]*): ?(/\S*)',ln)
    if r: req=re.sub(r'\?.*','',r.group(2))
    if 'Traceback (most recent call last)' in ln:
        close(cur); cur={'at':last,'frames':[],'exc':'','req':req}; req=''; continue
    if cur is None or cur['exc']: continue
    s=re.sub(r'^\S+[ T]\S+ ?(\+\d\d:\d\d)?: ','',ln)
    if s.strip().startswith('File '): cur['frames'].append(re.sub(r'.*/(apps|config|templates)/',r'/\1/',s.strip()))
    elif cur['frames'] and not s.startswith(' ') and re.match(r'^[A-Za-z_.]+(:|$)',s.strip()): cur['exc']=mask(s.strip())[:200]
close(cur)
for (exc,app),(n,a,b,req) in sorted(groups.items(), key=lambda x:x[1][2], reverse=True)[:30]:
    print(f'- {n} x {exc}'); print(f'     first {a} last {b} page {req}')
    for f in app: print('     ', f[:170])
"
done
echo "## web server answers (current log)"
L=/var/log/nginx/access.log
[ -r "$L" ] && nice -n 19 python3 - "$L" <<'EOF2'
import re, sys
from collections import Counter
status, pages, n = Counter(), Counter(), 0
for ln in open(sys.argv[1], errors='ignore'):
    m = re.search(r'"(?:[A-Z]+) (\S+) HTTP/[\d.]+" (\d{3}) ', ln); n += 1
    if not m: status['other'] += 1; continue
    status[m.group(2)] += 1
    if m.group(2)[0] == '5':
        pages[(m.group(2), re.sub(r'/\d+', '/:n', re.sub(r'\?.*', '', m.group(1))))[:2]] += 1
print(n, 'requests', dict(status.most_common(12)))
for (code, page), k in pages.most_common(15): print('-', k, 'x', code, re.sub(r'[A-Za-z0-9_-]{25,}', ':id', page)[:120])
EOF2
echo "## people whose profile could not be saved (count of different accounts, no names)"
pm2 jlist 2>/dev/null | python3 -c "
import json,sys
for p in json.load(sys.stdin):
    if not p['name'].endswith('-dev'): print(p['pm2_env'].get('pm_err_log_path',''))" | sort -u | while read -r L; do
  [ -f "$L" ] && grep -aohE "Error completing profile for user [^:]+" "$L"; done | sort -u | wc -l
