#!/usr/bin/env bash
# DEVELOPMENT only: tries the business sign-up forms, "add supplier" and two colliding stock updates with temporary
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
import tempfile, time, uuid
from unittest import mock
from django.conf import settings as s
assert 'locmem' in s.EMAIL_BACKEND and 'redis' not in str(s.CACHES).lower(), 'isolation not active'
assert 'prod' not in s.DATABASES['default']['NAME'], 'refusing: production database'
import pandas as pd
from django.contrib.auth.models import Group, User
from django.contrib.messages import get_messages
from django.db import OperationalError, transaction
from django.db.models.sql.compiler import SQLUpdateCompiler
from django.test import Client
from django.utils import timezone
from apps.bulkupload import friendly_errors, tasks
from apps.bulkupload.models import BulkUploadLog
from apps.bulkupload.tasks_mapping import process_nd_excel_task_with_mapping
from apps.globalapp.db_locks import named_lock
from apps.globalapp.models import Country
from apps.hold_and_memo.models import HoldDiamond
from apps.naturaldiamond.models import NaturalDiamond
from apps.usermanagement.models import Dealer, Supplier, UserProfile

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
def post(c, url, data):
    z = c.session; z.pop('_messages', None); z.save(); r = c.post(url, data)
    return r, ' '.join(str(m) for m in get_messages(r.wsgi_request))
counts = lambda: (User.objects.count(), Supplier.objects.count(), Dealer.objects.count(), NaturalDiamond.objects.count(), BulkUploadLog.objects.count(), HoldDiamond.objects.count())
before = counts()
print('real data: dealers', Dealer.objects.count(), '| without a company type', Dealer.objects.filter(company_type__isnull=True).count())
with named_lock(f'kjcheck-{tag}', 1) as held:
    chk('updates of one supplier can wait for each other', held)
india = Country.objects.filter(name__iexact='India').first() or Country.objects.first()
base = {'first_name': 'Asha', 'last_name': 'Shah', 'phone': '+919812309871', 'address_line1': '1 Ring Road', 'country': india.pk, 'pincode': '395001', 'same_as_billing': 'on',
        'company_name': 'Asha Gems', 'company_type': 'manufacturer & trader', 'nature_of_business': 'Natural Diamond', 'inventory_type': 'both', 'interest': 'buyer'}
real = SQLUpdateCompiler.execute_sql
def collide(times):
    left = [times]
    def execute(self, *a, **k):
        if self.query.model is HoldDiamond and left[0]:
            left[0] -= 1; raise OperationalError(1213, 'collision')
        return real(self, *a, **k)
    return mock.patch.object(SQLUpdateCompiler, 'execute_sql', execute)
MAP = {'supplier_stock_no': 'Stock', 'carat': 'Weight', 'price_per_carat_usd_supplier': 'Price', 'shape': 'Shape', 'color': 'Color', 'clarity': 'Clarity', 'polish': 'Pol',
       'symmetry': 'Sym', 'availability': 'Status', 'location': 'City', 'lab': 'Lab', 'report_number': 'Cert'}
with transaction.atomic():
    u, profile = person('dealer', 1); c = client(u); t = time.time()
    r, text = post(c, '/complete-profile/', {**base, 'company_name': 'x' * 151}); profile.refresh_from_db()
    chk('a too long text is named, nothing is saved', 'Company name is too long' in text and not profile.profile_completed, f'{time.time() - t:.2f}s')
    r, text = post(c, '/complete-profile/', base); profile.refresh_from_db()
    chk('a dealer can finish the profile as Manufacturer & Trader', r.status_code == 302 and profile.profile_completed and Dealer.objects.get(userprofile=profile).company_type == base['company_type'])
    admin, _ = person('superadmin', 1, staff=True); a = client(admin)
    new = {'username': f'kjcheck_new_{tag}', 'email': f'new.{tag}@example.com', 'password': f'Str0ng!{tag}', 'phone_no': '+919812309875', 'company-name': 'New Gems', 'contact-person-name': 'Asha',
           'address': 'x', 'pincode': '395001', 'country': india.pk, 'company_type': 'manufacturer & trader', 'inventory_type': 'both', 'nature_of_business': 'All', 'account_type': 'current'}
    r, text = post(a, '/kahaanadmin/add-supplier/', {**new, 'bank_name': 'x' * 101})
    chk('add supplier: refused, no login left behind', 'Bank name is too long' in text and not User.objects.filter(username=new['username']).exists())
    r, text = post(a, '/kahaanadmin/add-supplier/', new); sup = Supplier.objects.filter(userprofile__user__username=new['username']).first()
    chk('add supplier works', sup is not None)
    def upload(stock):
        path = tempfile.mkstemp(suffix='.xlsx', prefix='kjcheck_')[1]
        pd.DataFrame([{'Stock': n, 'Weight': 1.01, 'Price': 1000, 'Shape': 'Round', 'Color': 'G', 'Clarity': 'VS1', 'Pol': 'EX', 'Sym': 'EX', 'Status': x, 'City': 'Mumbai', 'Lab': 'GIA',
                       'Cert': str(6280000000 + int(n[1:]) + (5000 if n[0] == 'B' else 0))} for i, (n, x) in enumerate(stock.items())]).to_excel(path, index=False)
        process_nd_excel_task_with_mapping(path, sup.pk, 'add', 'x.xlsx', MAP, 'excel', run_in_background=False)
        return BulkUploadLog.objects.filter(supplier=sup).latest('pk')
    mine = lambda: dict(NaturalDiamond.objects.filter(supplier=sup).values_list('supplier_stock_no', 'availability'))
    upload({'A1': 'HOLD', 'A2': 'YES'})
    with mock.patch.object(tasks.time, 'sleep'), collide(1):
        log = upload({'A1': 'YES', 'A2': 'YES', 'A3': 'YES'})
    chk('a collision is saved again completely', log.status == 'SUCCESS' and mine() == {'A1': 'YES', 'A2': 'YES', 'A3': 'YES'})
    upload({'A1': 'HOLD'})
    with mock.patch.object(tasks.time, 'sleep'), collide(99):
        log = upload({'A1': 'YES', 'A4': 'YES'})
    chk('an update that cannot be saved is reported as failed', log.status == 'ERROR' and friendly_errors.BUSY in str(log.errors) and 'A4' not in mine())
    t = time.time(); log = upload({f'B{i}': 'YES' for i in range(300)})
    chk('300 stones', log.stock_added == 300, f'{time.time() - t:.1f}s')
    transaction.set_rollback(True)
chk('everything was rolled back', counts() == before and not User.objects.filter(username__endswith=tag).exists())
print('DONE')
PY
)
echo "$OUT" | grep -E "^(PASS|FAIL|DONE|real data)|Error" | cut -c1-260
