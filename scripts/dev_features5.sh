#!/usr/bin/env bash
# DEVELOPMENT only: tries the automatic stock updates, the "extra updates" overview and the cart reminder with temporary
# accounts and rolls everything back (one database transaction). No message is sent: e-mails stay in memory, the cache is in memory.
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
OUT=$(timeout 600 nice -n 10 "$PY" manage.py shell 2>&1 <<'PY'
import logging; logging.disable(logging.CRITICAL)
import glob, os, shutil, tempfile, time, uuid
from datetime import time as clock, timedelta
from unittest import mock
from django.conf import settings as s
assert 'locmem' in s.EMAIL_BACKEND and 'redis' not in str(s.CACHES).lower(), 'isolation not active'
assert 'prod' not in s.DATABASES['default']['NAME'], 'refusing: production database'
import pandas as pd
from django.contrib.auth.models import Group, User
from django.contrib.contenttypes.models import ContentType
from django.db import transaction
from django.test import Client
from django.utils import timezone
from apps.bulkupload import schedule_overlap, stock_files
from apps.bulkupload.interrupted import close_interrupted_uploads
from apps.bulkupload.models import BulkUploadLog, ScheduledUpload
from apps.bulkupload.scheduler import executor
from apps.cart_wishlist import reminders
from apps.cart_wishlist.models import Cart, CartItem, Wishlist
from apps.naturaldiamond.models import NaturalDiamond
from apps.usermanagement.models import Supplier, UserProfile

mock.patch('apps.dashboard.middleware.VisitorTrackingMiddleware.log_visit').start()
mock.patch('threading.Thread.start').start()
tag = uuid.uuid4().hex[:8]
def chk(name, ok, more=''):
    print(('PASS ' if ok else 'FAIL ') + name + (f' ({more})' if more else ''))
def person(role, n, staff=False):
    u = User.objects.create(username=f'kjcheck_{role}{n}_{tag}', email=f'{role}{n}.{tag}@example.com', is_staff=staff, is_superuser=staff)
    u.groups.add(Group.objects.get_or_create(name=role)[0])
    return u, UserProfile.objects.get_or_create(user=u)[0]
def client(u):
    c = Client(HTTP_HOST='testserver', REMOTE_ADDR='10.0.0.77', HTTP_ACCEPT='text/html', secure=True); c.force_login(u); c.get('/robots.txt'); return c
active = lambda: ScheduledUpload.objects.filter(is_active=True).select_related('supplier')

t = time.time(); groups = schedule_overlap.find_groups(active()); took = time.time() - t
extra = sum(len(g.extra) for g in groups)
print(f'real data: {active().count()} active updates, {len(groups)} supplier lists need a look, {extra} updates not needed, '
      f'{sum(g.clash for g in groups)} with different sources, {sum(len(g.file_missing) for g in groups)} without a file ({took:.2f}s)')
ftp = [x for x in active() if x.upload_source == 'ftp']
reads = [stock_files.file_to_read(x) for x in ftp]
chk('no file update reads an old working copy', not any(p and stock_files.is_working_copy(p) for p in reads), f'{len(ftp)} file updates, {sum(p is None for p in reads)} without any file')
print('uploads that never finished:', BulkUploadLog.objects.filter(status='IN_PROGRESS', created_at__lt=timezone.now() - timedelta(hours=6)).count())
counts = lambda: (NaturalDiamond.objects.count(), ScheduledUpload.objects.count(), active().count(), BulkUploadLog.objects.count(), CartItem.objects.count())
before = counts()
root = tempfile.mkdtemp(prefix='kjcheck_')
os.makedirs(root + '/uploads')
MAP = {'supplier_stock_no': 'Stock', 'carat': 'Weight', 'price_per_carat_usd_supplier': 'Price', 'shape': 'Shape', 'color': 'Color', 'clarity': 'Clarity', 'polish': 'Pol',
       'symmetry': 'Sym', 'availability': 'Status', 'location': 'City', 'lab': 'Lab', 'report_number': 'Cert'}
clocktick = iter(range(1, 99))
def put(name, *stock):
    path = f'{root}/uploads/{name}'
    pd.DataFrame([{'Stock': x, 'Weight': 1.01, 'Price': 1000, 'Shape': 'Round', 'Color': 'G', 'Clarity': 'VS1', 'Pol': 'EX', 'Sym': 'EX', 'Status': 'YES', 'City': 'Mumbai', 'Lab': 'GIA',
                   'Cert': str(6249000000 + abs(hash(x + tag)) % 999999)} for x in stock]).to_excel(path, index=False)
    when = time.time() - 9000 + next(clocktick) * 5; os.utime(path, (when, when)); return path
mail = []
try:
    with transaction.atomic(), mock.patch('apps.mails_notifications.email_service.EmailService.send_email_async', side_effect=lambda **k: mail.append(k) or True):
        u, profile = person('supplier', 1); admin, _ = person('superadmin', 2, staff=True); buyer, bp = person('enduser', 3)
        sup = Supplier.objects.create(userprofile=profile, company_name='Check', is_approved=True)
        def update(name): return ScheduledUpload.objects.create(supplier=sup, upload_source='ftp', diamond_type='ND', action='replace', frequency='daily', schedule_time=clock(9, 0),
                                                                field_mapping=MAP, source_config={'ftp_directory': root, 'ftp_file_path': name})
        stock = lambda: set(NaturalDiamond.objects.filter(supplier=sup).values_list('supplier_stock_no', flat=True))
        def run(x): x.refresh_from_db(); return executor.execute_scheduled_upload(x)
        put('one.xlsx', 'A1', 'A2'); first = update('one.xlsx'); t = time.time(); run(first)
        chk('a file update loads the stock and leaves nothing behind', stock() == {'A1', 'A2'} and os.listdir(root + '/uploads') == ['one.xlsx'], f'{time.time() - t:.2f}s')
        chk('the same file is not loaded twice', run(first).get('skipped'))
        os.remove(root + '/uploads/one.xlsx'); put('one_mapped.xlsx', 'OLD'); res = run(first)
        chk('an old working copy is never loaded', res.get('file_missing') and stock() == {'A1', 'A2'})
        put('two.xlsx', 'B1'); second, third = update('gone.xlsx'), update('gone too.xlsx')
        done = [run(x) for x in (first, second, third)]
        chk('a new file is loaded once by three updates', stock() == {'B1'} and sum(bool(r.get('skipped')) for r in done) == 2)
        c = client(u); t = time.time(); r = c.get('/bulk-uploads-schedules/'); html = r.content.decode()
        chk('the supplier sees the notice', r.status_code == 200 and 'Your automatic updates need a look' in html and 'File is gone' in html, f'{time.time() - t:.2f}s')
        c.post('/schedule/pause-extra/')
        chk('the button pauses only what is not needed', active().filter(supplier=sup).count() == 1 and active().count() == before[2] + 1 and stock() == {'B1'})
        a = client(admin); t = time.time(); r = a.get('/kahaanadmin/schedulers/'); html = r.content.decode()
        chk('admin page', r.status_code == 200 and (not groups or 'Automatic updates that need a look' in html), f'{time.time() - t:.2f}s, {len(html) // 1024} KB')
        r = a.get('/kahaanadmin/schedulers/', {'status': 'attention'}); chk('admin filter "Needs a look"', r.status_code == 200)
        t = time.time(); a.post('/kahaanadmin/schedulers/extra/deactivate/'); left = schedule_overlap.find_groups(active())
        chk('admin: pause all', not any(g.extra for g in left) and active().count() == before[2] + 1 - extra, f'{extra} paused, {time.time() - t:.2f}s')
        log = BulkUploadLog.objects.create(supplier=sup, diamond_type='ND', file_name='x.xlsx', upload_source='excel', action='append', status='IN_PROGRESS')
        BulkUploadLog.objects.filter(pk=log.pk).update(created_at=timezone.now() - timedelta(hours=7)); n = close_interrupted_uploads(); log.refresh_from_db()
        chk('an interrupted upload is closed with a reason', log.status == 'ERROR' and 'interrupted' in str(log.errors), f'{n} closed')
        # reminder: one temporary cart only
        now = timezone.now(); Cart.objects.update(reminder_sent_at=now + timedelta(days=60)); Wishlist.objects.update(reminder_sent_at=now + timedelta(days=60))
        stone = NaturalDiamond.objects.get(supplier=sup, supplier_stock_no='B1'); NaturalDiamond.objects.filter(pk=stone.pk).update(is_approved=True)
        cart = Cart.objects.create(userprofile=bp); item = CartItem.objects.create(cart=cart, content_type=ContentType.objects.get_for_model(NaturalDiamond), object_id=stone.pk)
        CartItem.objects.filter(pk=item.pk).update(added_at=now - timedelta(hours=30)); mail.clear(); t = time.time(); res = reminders.send_cart_wishlist_reminders(now=now)
        rows = mail[0]['context']['items'] if mail else []
        chk('the cart reminder has price and link', res['cart'] == 1 and len(rows) == 1 and rows[0]['price'].startswith('$') and stone.product_id == rows[0]['code'], f'{time.time() - t:.2f}s')
        NaturalDiamond.objects.filter(pk=stone.pk).update(availability='SOLD'); Cart.objects.filter(pk=cart.pk).update(reminder_sent_at=None); mail.clear()
        chk('no reminder for a sold stone', reminders.send_cart_wishlist_reminders(now=now)['cart'] == 0 and not mail)
        transaction.set_rollback(True)
finally:
    shutil.rmtree(root, ignore_errors=True)
chk('everything was rolled back', counts() == before and not User.objects.filter(username__endswith=tag).exists())
print('DONE')
PY
)
echo "$OUT" | grep -E "^(PASS|FAIL|DONE|real data|uploads that)|Error" | cut -c1-260
