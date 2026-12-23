#!/usr/bin/env bash
# READ-ONLY: per day/hour counts of WhatsApp codes sent / failed in the live app's logs. No numbers, names or codes.
set -uo pipefail
pm2 jlist | python3 -c "
import json,sys
for p in json.load(sys.stdin):
    if p['name'].endswith('_production'):
        e=p['pm2_env']; print(e.get('pm_out_log_path','')); print(e.get('pm_err_log_path',''))" | sort -u > /tmp/kj-otp-files
ls -1 "$1"/logs/*.log 2>/dev/null >> /tmp/kj-otp-files
while read -r f; do [ -r "$f" ] || continue
  tail -c 60000000 "$f" | grep -aE "\[WhatsApp|Netsofters" | python3 -c "
import sys,re,collections
c=collections.OrderedDict(); last=''
for l in sys.stdin:
    m=re.search(r'(20\d\d-\d\d-\d\d)[ T](\d\d)',l)
    if m: last=m.group(1)+' '+m.group(2)+'h'
    k='sent' if 'sent successfully' in l else 'fell back to e-mail' if 'Fallback' in l else 'failed' if re.search('fail|error|exception',l,re.I) else None
    if k:
        s=re.search(r'\b(status|HTTP)\D{0,12}([45]\d\d)\b',l); c.setdefault(last,collections.Counter())[k+(' '+s.group(2) if s else '')]+=1
print('file with',sum(sum(x.values()) for x in c.values()),'results')
for t,x in list(c.items())[-15:]: print('  ',t or 'no time',dict(x))"
done < /tmp/kj-otp-files; rm -f /tmp/kj-otp-files; date '+now %F %H:%M %Z'
