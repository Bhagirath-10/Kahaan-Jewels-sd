#!/usr/bin/env bash
# READ-ONLY: how many e-mails each site tried to send, by hour, type and result. Counts only.
set -uo pipefail
for L in _production -dev; do
D=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('$L')),''))")
cd "$D" || continue; echo "== site $L"; PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PY'
import re, collections
from datetime import timedelta
from django.conf import settings as s
from django.utils import timezone
from django.core.cache import cache
from apps.mails_notifications.models import EmailLog
now=timezone.now(); last=EmailLog.objects.order_by('-id').values_list('id',flat=True).first() or 0
q=list(EmailLog.objects.filter(id__gt=last-20000,created_at__gte=now-timedelta(hours=48)).values_list('created_at','email_type','status','error_message','recipient_email'))
print('messages in 48h',len(q),'| in 24h',sum(r[0]>=now-timedelta(hours=24) for r in q))
d=collections.Counter((timezone.localtime(r[0]).strftime('%d %b %H')+'h',r[2]) for r in q)
for k,v in sorted(d.items())[-60:]: print('  ',*k,v)
t=collections.Counter((r[1],r[2]) for r in q if r[0]>=now-timedelta(hours=24))
print('by type, 24h'); [print('  ',*k,v) for k,v in t.most_common(15)]
e=collections.Counter(re.sub(r'\S+@\S+','…',re.sub(r'\s+',' ',(r[3] or '')))[:70] for r in q if r[2]!='SENT' and r[0]>=now-timedelta(hours=24))
print('errors, 24h'); [print('  ',v,k) for k,v in e.most_common(6)]
print('different recipients 24h',len({r[4] for r in q if r[0]>=now-timedelta(hours=24)}))
print('dev counter',cache.get(f'dev-mail-count:{timezone.localdate():%Y%m%d}'),'| WhatsApp address v3:', '/v3/' in s.WHATSAPP_API_URL,'| key type eab:', str(s.WHATSAPP_SECURITY_KEY).startswith('eab_'))
PY
done; echo DONE
