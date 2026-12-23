#!/usr/bin/env bash
# READ-ONLY: how messages (e-mail, WhatsApp) and background jobs are set up for development, and how
# much contact data the development database holds. Counts and yes/no only: no secret, address or number.
set -uo pipefail
dir_of() { pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('$1')),''))"; }
DEV=$(dir_of -dev); LIVE=$(dir_of _production)
echo "dev and live folders differ: $([ -n "$DEV" ] && [ "$DEV" != "$LIVE" ] && echo yes || echo NO)"
echo "development code: $(git -C "$DEV" rev-parse --short HEAD)"
echo "== PM2 apps and folder"
pm2 jlist | DEV="$DEV" LIVE="$LIVE" python3 -c "
import json,sys,os
K=('EMAIL','WHATSAPP','REDIS','CELERY','DATABASE','DJANGO','KJ_','OTP')
for p in json.load(sys.stdin):
    e=p['pm2_env']; c=e.get('pm_cwd','')
    print('-',p['name'],e.get('status'),'| folder:','dev' if c==os.environ['DEV'] else 'live' if c==os.environ['LIVE'] else 'other','| PM2 env names:',sorted({k for d in (e,e.get('env') or {}) for k in d if k.startswith(K)}))"
echo "== crontab lines (commands only)"
crontab -l 2>/dev/null | grep -vE '^\s*#|^\s*$' | sed -E 's/(PASS|KEY|TOKEN|SECRET)[A-Z_]*=[^ ]+/\1=…/g' | cut -c1-220
ls /etc/cron.d; grep -lE 'manage.py|kahaan|Deployment' /etc/cron.d/* 2>/dev/null
echo "== env names set / blank (names only)"
for d in "$DEV" "$LIVE"; do [ "$d" = "$DEV" ] && echo "[dev]" || echo "[live]"; grep -hE '^#? *(EMAIL_|ADMIN_|WHATSAPP_|REDIS_|CELERY_|KJ_|OTP_|DJANGO_ENV|DEFAULT_FROM)' "$d/.env" | awk -F= '{v=$2; gsub(/[ "\047]/,"",v); print "  " $1 "=" (v==""?"BLANK":"set")}' | sort; done
show() { cd "$1" || return; PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
WHO=$2 nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PY'
import os,hashlib
from django.conf import settings as s
h=lambda v: hashlib.sha256(('kj'+str(v)).encode()).hexdigest()[:8]
d=s.DATABASES['default']; w=os.environ['WHO']
print(f'[{w}] environment {s.DJANGO_ENVIRONMENT} DEBUG {s.DEBUG}')
print(f'[{w}] database id', h((d.get("HOST"),str(d.get("PORT")),d["NAME"])), '| server id', h(d.get('HOST')), '| name has prod:', 'prod' in str(d['NAME']))
print(f'[{w}] queue id', h(getattr(s,'CELERY_BROKER_URL','')), '| cache id', h(str(s.CACHES['default'].get('LOCATION'))), '| jobs in process:', getattr(s,'CELERY_TASK_ALWAYS_EAGER',False))
print(f'[{w}] e-mail backend', s.EMAIL_BACKEND, '| host set', bool(s.EMAIL_HOST), '| known host', next((k for k in ('gmail','hostinger','zoho','amazonaws','sendgrid','brevo','localhost','127.0.0.1','invalid') if k in str(s.EMAIL_HOST)),'other'), '| port', s.EMAIL_PORT, '| user set', bool(s.EMAIL_HOST_USER), '| password set', bool(s.EMAIL_HOST_PASSWORD), '| account id', h(s.EMAIL_HOST_USER))
print(f'[{w}] WhatsApp provider', s.WHATSAPP_PROVIDER, '| default address:', 'officialapis.com' in s.WHATSAPP_API_URL, '| key set', bool(s.WHATSAPP_SECURITY_KEY), len(s.WHATSAPP_SECURITY_KEY), '| key id', h(s.WHATSAPP_SECURITY_KEY))
PY
}
echo "== effective settings"; show "$LIVE" live; show "$DEV" dev
echo "== development contact data"
cd "$DEV"; PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PY'
import re,datetime
from zoneinfo import ZoneInfo
from django.apps import apps
from django.contrib.auth.models import User
from django.db.models import Count
t0=datetime.datetime.now(ZoneInfo('Asia/Kolkata')).replace(hour=0,minute=0,second=0,microsecond=0)
U=User.objects
print('users',U.count(),'| joined today (IST)',U.filter(date_joined__gte=t0).count(),'| staff/superuser',U.filter(is_staff=True).count(),U.filter(is_superuser=True).count(),'| username is an e-mail',U.filter(username__contains='@').count(),'| username is a number',U.filter(username__regex=r'^[+]?[0-9 -]{8,}$').count(),'| blank e-mail',U.filter(email='').count())
print('by group',list(U.values_list('groups__name').annotate(n=Count('id'))))
P=re.compile(r'e?mail|phone|mobile|whatsapp',re.I)
for m in apps.get_models():
    f=[x for x in m._meta.concrete_fields if P.search(x.name) and x.get_internal_type() in ('CharField','EmailField','TextField','JSONField')]
    if f:
        out=[]
        for x in f:
            n=sum(1 for v in m.objects.values_list(x.name,flat=True).iterator() if v and re.search(r'\S+@\S+\.\w+|\d{8,}',str(v)))
            if n: out.append(f'{x.name} {n}')
        if out: print(m._meta.db_table,m.objects.count(),'|',', '.join(out))
SU=[m for m in apps.get_models() if m.__name__=='ScheduledUpload']
for m in SU: print('scheduled uploads',m.objects.count(),'active',m.objects.filter(is_active=True).count() if any(f.name=='is_active' for f in m._meta.fields) else '?')
PY
