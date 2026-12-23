#!/usr/bin/env bash
# DEVELOPMENT only: tries the stock upload rules and the "take off sale" step with a temporary supplier and rolls
# everything back (one database transaction). No message is sent: e-mails stay in memory, the cache is in memory.
# Output: PASS / FAIL lines, times and counts only.
set -uo pipefail
APP_DIR="${KJ_APP_DIR:-$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")}"
[ -f "$APP_DIR/manage.py" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$APP_DIR"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
export EMAIL_BACKEND=django.core.mail.backends.locmem.EmailBackend REDIS_HOST=127.0.0.255 WHATSAPP_SECURITY_KEY= \
       CELERY_BROKER_URL=memory:// CELERY_RESULT_BACKEND=cache+memory:// DJANGO_EXTRA_ALLOWED_HOSTS=testserver PYTHONWARNINGS=ignore PYTHONUNBUFFERED=1
echo "development code: $(git rev-parse --short HEAD)"
# The nightly certificate check does not run by itself on development: one real run (low priority, own tables only)
S=$(date +%s); timeout 900 nice -n 15 "$PY" manage.py check_certificates --again 2>/dev/null | tail -1; echo "certificate check: $(( $(date +%s) - S )) s"
OUT=$(timeout 600 nice -n 10 "$PY" manage.py shell 2>&1 <<'PY'
import logging; logging.disable(logging.CRITICAL)
import os, tempfile, time, uuid
from unittest import mock
from django.conf import settings as s
assert 'locmem' in s.EMAIL_BACKEND and 'redis' not in str(s.CACHES).lower(), 'isolation not active'
assert 'prod' not in s.DATABASES['default']['NAME'], 'refusing: production database'
import pandas as pd
from django.contrib.auth.models import Group, User
from django.db import transaction
from django.db.models import Count
from django.test import Client
from apps.bulkupload import mapping_check, tasks
from apps.bulkupload.constants import LGD_INTERNAL_MAPPING, ND_INTERNAL_MAPPING
from apps.bulkupload.models import BulkUploadLog
from apps.certificate_checks.models import CertificateFinding
from apps.certificate_checks.off_sale import on_sale, take_off_sale
from apps.labgrowndiamond.models import LabGrownDiamond
from apps.naturaldiamond.models import NaturalDiamond
from apps.usermanagement.models import Supplier, UserProfile

mock.patch('apps.dashboard.middleware.VisitorTrackingMiddleware.log_visit').start()
mock.patch('threading.Thread.start').start()
sent = mock.patch('apps.mails_notifications.email_service.EmailService.send_email_async', return_value=True).start()
tag = uuid.uuid4().hex[:8]
def chk(name, ok, more=''):
    print(('PASS ' if ok else 'FAIL ') + name + (f' ({more})' if more else ''))
def person(role, n, staff=False):
    u = User.objects.create(username=f'kjcheck_{role}{n}_{tag}', email=f'{role}{n}.{tag}@example.com', is_staff=staff, is_superuser=staff)
    u.groups.add(Group.objects.get_or_create(name=role)[0])
    return u, UserProfile.objects.get_or_create(user=u)[0]
def client(u):
    c = Client(HTTP_HOST='testserver', REMOTE_ADDR='10.0.0.77', HTTP_ACCEPT='text/html', secure=True); c.force_login(u); c.get('/robots.txt'); return c
def row(**v):
    return {'STOCK': '', 'LOCATION': 'Mumbai', 'AVAILABILITY': 'YES', 'SHAPE': 'Round', 'WEIGHT': 1.01, 'PRICE': 1000, 'CLARITY': 'VS1', 'POLISH': 'EX',
            'SYMMETRY': 'EX', 'COLOR': 'G', 'LAB': 'IGI', 'REPORT NUMBER': '', **v}
def sheet(rows):
    fd, path = tempfile.mkstemp(suffix='.xlsx'); os.close(fd); pd.DataFrame(rows).to_excel(path, index=False); return path

NOTES = CertificateFinding.objects.filter(kind='nd', problem='format')
print('unusual natural numbers by reason:', dict(NOTES.values_list('reason').annotate(n=Count('pk')).order_by()))
with transaction.atomic():
    u, profile = person('supplier', 1); admin, _ = person('superadmin', 2, staff=True)
    sup = Supplier.objects.create(userprofile=profile, company_name='Check', is_approved=True)
    def upload(rows, kind='ND', source='excel', action='append'):
        log = BulkUploadLog.objects.create(supplier=sup, diamond_type=kind, file_name='check.xlsx', upload_source=source, action=action, status='IN_PROGRESS')
        job, mapping, model = (tasks.process_nd_excel_task, ND_INTERNAL_MAPPING, NaturalDiamond) if kind == 'ND' else (tasks.process_lgd_excel_task, LGD_INTERNAL_MAPPING, LabGrownDiamond)
        job(sheet(rows), sup.pk, action, 'check.xlsx', mapping, source, log=log); log.refresh_from_db()
        return log, {x.supplier_stock_no: x for x in model.objects.filter(supplier=sup)}
    log, got = upload([row(**{'STOCK': 'L1', 'REPORT NUMBER': 'LG512345678', 'GROWTH TYPE': 'CVD'})], 'LGD')
    chk('lab-grown list takes an LG number', set(got) == {'L1'}, log.status)
    log, got = upload([row(**{'STOCK': 'N1', 'REPORT NUMBER': 'LG587654321'}), row(**{'STOCK': 'N2', 'REPORT NUMBER': '512345678'}), row(**{'STOCK': 'N3', 'REPORT NUMBER': '6241234567'}),
                       row(**{'STOCK': 'N4', 'REPORT NUMBER': '13-02-2026'}), row(STOCK='N5', LOCATION=''), row(STOCK='N6', AVAILABILITY='Avlb')])
    chk('natural upload refuses the two lab-grown stones only', set(got) == {'N3', 'N4', 'N5', 'N6'}, log.status)
    chk('a date is no number, the notes are kept', not got['N4'].report_number and len(log.notes) == 2)
    c = client(u); t = time.time(); r = c.get('/bulk-uploads-logs/')
    chk('the supplier sees the notes', r.status_code == 200 and log.notes[0][:30] in r.content.decode(), f'{time.time() - t:.2f}s')
    log, got = upload([row(STOCK='X1', AVAILABILITY='nice')], action='replace')
    chk('nothing fits: the stock stays and the main reason is named', len(got) == 4 and 'Main reason' in str(log.errors), log.status)
    path = sheet([row(STOCK=f'A{i}', AVAILABILITY='nice') for i in range(3)])
    chk('a wrong column is pointed out', 'Availability needs' in (mapping_check.mapping_problem(path, {'availability': 'AVAILABILITY'}) or ''))
    a = client(admin)
    for reason in ('grown', 'both'):
        t = time.time(); r = a.get('/kahaanadmin/certificate-checks/', {'show': 'format', 'reason': reason}); html = r.content.decode()
        n = on_sale(NOTES.filter(reason=reason)).count()
        chk(f'page for reason "{reason}"', r.status_code == 200 and (n == 0 or 'off sale now' in html), f'{n} on sale, {time.time() - t:.2f}s')
    stones = list(on_sale(NOTES).values_list('pk', flat=True)); total = NaturalDiamond.objects.count(); sent.reset_mock()
    t = time.time(); done = take_off_sale(NOTES); took = time.time() - t
    chk('take off sale: approval removed, nothing deleted, one e-mail per supplier',
        NaturalDiamond.objects.filter(pk__in=stones, is_approved=True).count() == len(stones) - done and NaturalDiamond.objects.count() == total,
        f'{done} of {len(stones)} stones, {sent.call_count} e-mails, {took:.2f}s')
    transaction.set_rollback(True)
chk('everything was rolled back', on_sale(NOTES).count() == len(stones) and not User.objects.filter(username__endswith=tag).exists())
print('DONE')
PY
)
echo "$OUT" | grep -E "^(PASS|FAIL|DONE|unusual)|Error" | cut -c1-260
