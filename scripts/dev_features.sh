#!/usr/bin/env bash
# DEVELOPMENT only: opens the buyer features with the development stock as temporary users and rolls
# everything back (one database transaction). No message is sent: e-mails stay in memory, the cache is
# in memory. Output: PASS / FAIL lines, times and counts only.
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
import json, time, uuid
from datetime import timedelta
from decimal import Decimal
from unittest import mock
from django.conf import settings as s
assert 'locmem' in s.EMAIL_BACKEND and 'redis' not in str(s.CACHES).lower(), 'isolation not active'
assert 'prod' not in s.DATABASES['default']['NAME'], 'refusing: production database'
from django.contrib.auth.models import Group, User
from django.contrib.contenttypes.models import ContentType
from django.core import mail
from django.db import transaction
from django.db.models import F
from django.test import Client
from django.urls import reverse
from django.utils import timezone
from apps.hold_and_memo.models import HoldDiamond
from apps.labgrowndiamond.models import LabGrownDiamond
from apps.naturaldiamond.models import NaturalDiamond
from apps.saved_searches.models import SavedSearch
from apps.usermanagement.models import Dealer, UserProfile

mock.patch('apps.dashboard.middleware.VisitorTrackingMiddleware.log_visit').start()
mock.patch('threading.Thread.start').start()
tag = uuid.uuid4().hex[:8]

def chk(name, ok, more=''):
    print(('PASS ' if ok else 'FAIL ') + name + (f' ({more})' if more else ''))

def person(role, n, staff=False):
    u = User.objects.create(username=f'kjcheck_{role}_{tag}', email=f'{role}.{tag}@example.com', first_name='Check',
                            last_name='User', is_staff=staff, is_superuser=staff)
    u.groups.add(Group.objects.get_or_create(name=role)[0])
    p, _ = UserProfile.objects.get_or_create(user=u)
    p.phonenumber = f'+9100000{n:05d}'; p.mobile_verified = p.email_verified = p.profile_completed = True; p.save()
    if role == 'dealer':
        d, _ = Dealer.objects.get_or_create(userprofile=p); d.is_approved = True; d.save()
    return u

def client(u):
    c = Client(HTTP_HOST='testserver', REMOTE_ADDR='10.0.0.77', HTTP_ACCEPT='text/html', secure=True)
    c.force_login(u)
    c.get('/robots.txt')  # a new test client loads the middleware (static file list) once: not part of the page times
    return c

def opened(c, method, url, *a, **k):
    t = time.time()
    r = getattr(c, method)(url, *a, **k)
    return r, (r.content.decode(errors='replace') if not r.streaming else ''), f'{r.status_code}, {time.time() - t:.2f}s'

with transaction.atomic():
    dealer, customer, admin = person('dealer', 1), person('enduser', 2), person('superadmin', 3, staff=True)
    picks = {}
    for model, kind, url in ((NaturalDiamond, 'nd', '/natural-diamonds/'), (LabGrownDiamond, 'lgd', '/labgrown-diamonds/')):
        r, html, info = opened(client(dealer), 'get', url, {'available': 'yes', 'carat_min': '0.5'})
        chk(f'{kind} list opens with Save, Compare and Find by Numbers', r.status_code == 200 and 'Save this search' in html
            and 'compare' in html.lower() and reverse('stone_lookup') in html, info)
        stones = list(model.objects.filter(is_approved=True, availability='YES', supplier__is_approved=True, product_id__gt='')
                      .select_related('supplier').order_by('-pk')[:40])
        shown = [x for x in stones if x.product_id in html] or stones
        picks[kind] = shown[:2]
        print(f'     {kind}: {model.objects.filter(is_approved=True, availability="YES").count()} stones on sale')
    every = picks['nd'] + picks['lgd']
    hidden = [str(v) for x in every for v in (x.supplier_stock_no, x.supplier.company_name) if v and len(str(v)) > 4
              and str(v) not in x.product_id]
    leak = lambda html: sum(v in html for v in hidden)
    ids = [x.product_id for x in every]

    for name, who in (('dealer', dealer), ('customer', customer)):
        r, html, info = opened(client(who), 'get', reverse('compare-diamonds'), {'ids': ','.join(ids)})
        n = sum(i in html for i in ids)
        chk(f'compare: {name} sees the chosen stones', r.status_code == 200 and n == len(ids), f'{info}, {n} of {len(ids)}')
        chk(f'compare: no supplier detail for the {name}', leak(html) == 0)
    r, html, info = opened(client(dealer), 'post', reverse('stone_lookup'), {'numbers': '\n'.join(ids + ['ND-NOSUCH'])})
    n = sum(i in html for i in ids)
    chk('find stones by number', r.status_code == 200 and n == len(ids) and 'ND-NOSUCH' in html, f'{info}, {n} of {len(ids)}')
    chk('find stones: no supplier detail', leak(html) == 0)
    r = client(customer).get(reverse('stone_lookup'))
    chk('find stones is closed for customers', r.status_code in (302, 403), str(r.status_code))
    r, _, info = opened(client(dealer), 'post', reverse('stone_lookup_excel'), {'numbers': '\n'.join(ids)})
    chk('find stones: Excel file', r.status_code == 200 and 'attachment' in r.get('Content-Disposition', ''), info)

    c = client(customer)
    r, _, info = opened(c, 'post', reverse('saved_searches:save'), {
        'address': '/natural-diamonds/?available=yes&carat_min=0.9&carat_max=1.1&color=D', 'name': f'Check {tag}', 'alert': 'instant'})
    mine = SavedSearch.objects.filter(user=customer).first()
    chk('a search is saved', mine is not None, f'{info}, alert {mine.alert if mine else "-"}')
    r, html, info = opened(c, 'get', reverse('saved_searches:list'))
    chk('My Saved Searches shows it', r.status_code == 200 and f'Check {tag}' in html, info)
    if mine:
        r, _, info = opened(c, 'get', reverse('saved_searches:run', args=[mine.pk]), follow=True)
        chk('the saved search opens the list', r.status_code == 200 and 'carat_min=0.9' in str(r.redirect_chain), info)
        r = client(dealer).get(reverse('saved_searches:run', args=[mine.pk]))
        chk("another person's search is not opened", r.status_code == 302 and r.url == reverse('saved_searches:list'), str(r.status_code))

    x = picks['nd'][0]
    r = c.post(reverse('add-to-wishlist-ajax'), json.dumps({'product_id': x.pk, 'product_type': 'naturaldiamond'}), content_type='application/json')
    r, html, info = opened(c, 'get', reverse('view-wishlist'))
    chk('wishlist shows the saved diamond', r.status_code == 200 and x.product_id in html and leak(html) == 0, info)

    for x in every:
        now = timezone.now()
        HoldDiamond.objects.create(userprofile=dealer.userprofile, content_type=ContentType.objects.get_for_model(type(x)), object_id=x.pk,
                                   status='APPROVED', is_active=True, duration_hours=48, hold_start=now, hold_expiry=now + timedelta(hours=48))
    for url in ('/dashboard/', '/dashboard/my-holds-memos-offers/'):
        r, html, info = opened(client(dealer), 'get', url)
        chk(f'{url}: Kahaan numbers, no supplier number', r.status_code == 200 and any(i in html for i in ids) and leak(html) == 0, info)

    r, html, info = opened(client(admin), 'get', reverse('mails_notifications:admin_notification_settings'))
    chk('admin: settings for both alerts', r.status_code == 200 and 'Wishlist alerts' in html and 'aved' in html, info)

    from apps.cart_wishlist.wishlist_alerts import send_wishlist_alerts
    from apps.saved_searches.alerts import check_saved_searches
    problems = []
    class Keep(logging.Handler):
        def emit(self, r): problems.append(r.getMessage())
    logging.disable(logging.WARNING); keep = Keep(level=logging.ERROR)
    for n in ('', 'apps.saved_searches.alerts', 'apps.cart_wishlist.wishlist_alerts'): logging.getLogger(n).handlers = [keep]
    to_customer = lambda: sum(customer.email in m.to for m in mail.outbox)
    HoldDiamond.objects.filter(userprofile=dealer.userprofile).delete()

    mail.outbox = []; t = time.time(); got = send_wishlist_alerts()
    chk('wishlist job: nothing changed, no message for the customer', to_customer() == 0, f'{time.time() - t:.1f}s, {got}')
    NaturalDiamond.objects.filter(pk=picks['nd'][0].pk).update(price_usd=F('price_usd') * Decimal('0.8'), price_per_carat_usd=F('price_per_carat_usd') * Decimal('0.8'))
    mail.outbox = []; got = send_wishlist_alerts()
    chk('wishlist job: 20 % cheaper gives one e-mail', to_customer() == 1, str(got))

    mail.outbox = []; t = time.time(); check_saved_searches()
    chk('saved search job: stock already on sale is not reported', to_customer() == 0, f'first pass {time.time() - t:.1f}s')
    NaturalDiamond.objects.bulk_create([NaturalDiamond(product_id=f'ND-CHK{tag}', slug=f'chk-{tag}', supplier=picks['nd'][0].supplier,
        is_approved=True, availability='YES', shape='Round', carat=Decimal('1.00'), color='D', clarity='VS1', price_usd=Decimal('1000'),
        price_per_carat_usd=Decimal('1000'), supplier_stock_no=f'CHK{tag}', upload_source='manual')])
    mail.outbox = []; t = time.time(); check_saved_searches(now=timezone.now() + timedelta(minutes=2))
    chk('saved search job: a new matching stone gives one e-mail', to_customer() == 1, f'{time.time() - t:.1f}s')
    chk('... with the Kahaan number only', all(f'CHK{tag}' not in str(m.message()).replace(f'ND-CHK{tag}', '') for m in mail.outbox))
    chk('no error in the two jobs', not problems, '; '.join(problems)[:120])
    print(f'     e-mails kept in memory: {len(mail.outbox)}')
    transaction.set_rollback(True)
chk('everything rolled back', not User.objects.filter(username__contains=tag).exists() and not SavedSearch.objects.filter(name__contains=tag).exists())
print('END')
PY
)
echo "$OUT" | grep -E '^(PASS|FAIL|END|     |STEP|[A-Za-z_.]+(Error|Exception|DoesNotExist))' | sed -E 's/[^ ]+@[^ ]+/…@…/g' | cut -c1-240
echo "$OUT" | grep -q '^END' && ! echo "$OUT" | grep -q '^FAIL' || { echo "$OUT" | grep -E '^  File' | grep -v site-packages | tail -4 | cut -c1-160; echo "STOP: the check did not pass"; exit 1; }
echo "DONE"
