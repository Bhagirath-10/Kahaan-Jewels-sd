#!/usr/bin/env bash
# DEVELOPMENT only: opens the sharing, insight and referral features with the development stock as temporary users and rolls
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
# The nightly price comparison does not run by itself on development: one real run (low priority, own tables only)
if grep -q "apps.market_insights" config/settings.py; then
  S=$(date +%s); timeout 900 nice -n 15 "$PY" manage.py update_price_positions 2>/dev/null | tail -1; echo "price comparison: $(( $(date +%s) - S )) s"
fi
OUT=$(timeout 600 nice -n 10 "$PY" manage.py shell 2>&1 <<'PY'
import logging; logging.disable(logging.CRITICAL)
import json, re, time, uuid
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
    u = User.objects.create(username=f'kjcheck_{role}{n}_{tag}', email=f'{role}{n}.{tag}@example.com', first_name='Check',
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
    dealer, other, customer, admin = person('dealer', 1), person('dealer', 2), person('enduser', 3), person('superadmin', 4, staff=True)

    # ---- the diamond lists, first opening (nothing remembered) and second opening
    from django.core.cache import cache
    c = client(dealer); c.get('/dashboard/')
    for url in ('/natural-diamonds/', '/natural-diamonds/?available=yes&carat_min=0.5', '/labgrown-diamonds/',
                '/labgrown-diamonds/?available=yes&carat_min=0.5', '/labgrown-diamonds/?sort=price_desc&page=5'):
        cache.clear()
        r, html, first = opened(c, 'get', url)
        r2, _, second = opened(c, 'get', url)
        rows = len(set(re.findall(r'data-row-id="(\d+)"', html)))
        chk(f'list {url}', r.status_code == r2.status_code == 200 and rows > 0, f'{rows} stones, first {first}, again {second}')

    # ---- share with a client
    picks = []
    for model, kind in ((NaturalDiamond, 'naturaldiamond'), (LabGrownDiamond, 'labgrowndiamond')):
        picks += [(kind, x) for x in model.objects.filter(is_approved=True, availability='YES', supplier__is_approved=True, price_usd__gt=0)
                  .select_related('supplier').order_by('-pk')[:2]]
    keys = [f'{kind}-{x.pk}' for kind, x in picks]
    r, html, info = opened(c, 'get', reverse('client_link_new'), {'stones': ','.join(keys)})
    chk('share: the form opens with the chosen diamonds', r.status_code == 200 and all(k in html for k in keys), info)
    form = {'stones': ','.join(keys), 'label': f'note-{tag}', 'message': 'Hello', 'days': '3', 'currency': 'USD', 'show_pictures': 'on'}
    for k in keys: form |= {f'mode_{k}': 'markup', f'value_{k}': '17'}
    d = dealer.userprofile.dealer; d.company_name = f'Check Jewellers {tag}'; d.save()
    r, _, info = opened(client(User.objects.get(pk=dealer.pk)), 'post', reverse('client_link_new'), form)
    from apps.client_share.models import ClientLink
    from apps.client_share import live
    link = ClientLink.objects.filter(user=dealer).first()
    chk('share: the link is created', link is not None, info)
    if link:
        page = reverse('client_page', args=[link.token])
        visitor = Client(HTTP_HOST='testserver', REMOTE_ADDR='10.0.0.78', HTTP_ACCEPT='text/html', secure=True)
        r, html, info = opened(visitor, 'get', page)
        lines = live.load([ClientLink.objects.prefetch_related('stones').get(pk=link.pk)], dealer)[link.pk]
        prices = [line.price_text for line in lines if line.price_text]
        secret = {f'note-{tag}', 'supplier_stock'} | {line.cost_text for line in lines if line.cost_text} - set(prices)
        for _, x in picks:
            secret |= {str(v) for v in (x.product_id, x.supplier_stock_no, x.supplier.company_name, x.report_number) if v and len(str(v)) > 4}
        found = sum(v in html for v in secret)
        chk('share: the client sees the dealer and the dealer prices', r.status_code == 200 and f'Check Jewellers {tag}' in html
            and prices and all(p in html for p in prices), f'{info}, {len(prices)} prices')
        chk('share: no cost price, supplier, stock or certificate number on the page', found == 0, f'{found} found')
        chk('share: search engines are kept out', 'noindex' in r.get('X-Robots-Tag', '') and 'no-store' in r.get('Cache-Control', ''))
        got = []
        for n in range(1, len(keys) + 1):
            t = time.time(); r = visitor.get(reverse('client_photo', args=[link.token, n])); got.append(f'{r.status_code} {len(r.content) // 1024} KB {time.time() - t:.1f}s')
        chk('share: every photo is a new small picture', all(g.startswith('200') for g in got), '; '.join(got))
        r = client(other).get(reverse('client_link_edit', args=[link.pk]))
        chk("share: another dealer cannot open it", r.status_code == 302 and r.url == reverse('client_links'), str(r.status_code))
        r = client(customer).get(reverse('client_links'))
        chk('share: closed for customers', r.status_code in (302, 403), str(r.status_code))
        c = client(User.objects.get(pk=dealer.pk))
        r, html, info = opened(c, 'get', reverse('client_links'))
        chk('share: My Client Links shows it', r.status_code == 200 and link.token in html, info)
        c.post(reverse('client_link_show', args=[link.pk]), {'pin': '4826'})
        r = c.get('/natural-diamonds/')
        chk('client mode: the rest of the site is closed', r.status_code == 302 and r.url == reverse('client_mode'), str(r.status_code))
        chk('client mode: the shared page opens', c.get(page).status_code == 200)
        c.post(reverse('client_mode'), {'pin': '4826'})
        chk('client mode: the PIN opens the site again', c.get('/natural-diamonds/').status_code == 200)
        c.post(reverse('client_link_stop', args=[link.pk]))
        r = visitor.get(page)
        chk('share: a stopped link names nobody', r.status_code == 404 and f'Check Jewellers {tag}' not in r.content.decode(), str(r.status_code))

    # ---- supplier insights
    from django.db.models import Count
    from apps.market_insights.models import PricePosition, PriceRun, SearchDemand
    from apps.market_insights.search_counts import write_counts
    run = PriceRun.objects.filter(pk=1).first()
    print('     compared:', run.stones if run else 0, 'stones;', dict(PricePosition.objects.values_list('position').annotate(n=Count('pk')).order_by()))
    top = PricePosition.objects.values('supplier').annotate(n=Count('pk')).order_by('-n').first()
    if top:
        from apps.usermanagement.models import Supplier
        owner = Supplier.objects.select_related('userprofile__user').get(pk=top['supplier'])
        rivals = [n for n in Supplier.objects.exclude(pk=owner.pk).values_list('company_name', flat=True) if n and len(n) > 5]
        for kind in ('nd', 'lgd'):
            r, html, info = opened(client(owner.userprofile.user), 'get', reverse('supplier_price_position'), {'type': kind})
            chk(f'price position {kind}: opens for the largest supplier, names no other supplier', r.status_code == 200
                and not any(n in html for n in rivals), f"{info}, {top['n']} stones")
    c = client(customer)
    before = SearchDemand.objects.count()
    # searches are never counted inside a transaction that may be undone, which is what this check runs in
    with mock.patch('apps.market_insights.search_counts.cache_allowed', return_value=True):
        c.get('/natural-diamonds/', {'color': 'D', 'carat_min': '1', 'carat_max': '1.49'})
    write_counts()
    chk('buyer demand: a search is counted', SearchDemand.objects.filter(topic='color', value='D').exists(), f'{SearchDemand.objects.count() - before} new rows')
    r, html, info = opened(client(admin), 'get', reverse('admin_buyer_demand'))
    chk('buyer demand: admin page opens', r.status_code == 200, info)
    chk('buyer demand: closed for customers', c.get(reverse('admin_buyer_demand')).status_code in (302, 403))

    # ---- refer a friend: switched off
    from apps.referrals.models import ReferralSettings
    chk('refer a friend: switched off', not ReferralSettings.get_solo().is_on)
    chk('refer a friend: the page does not exist for buyers', c.get(reverse('referrals:mine')).status_code == 404)
    chk('refer a friend: no menu entry', reverse('referrals:mine') not in c.get('/dashboard/').content.decode())
    r = Client(HTTP_HOST='testserver', REMOTE_ADDR='10.0.0.79', secure=True).get(reverse('register'), follow=True)
    chk('refer a friend: sign-up has no invite box', r.status_code == 200 and 'invite_code' not in r.content.decode(), str(r.status_code))
    for name in ('admin_list', 'settings'):
        r, html, info = opened(client(admin), 'get', reverse(f'referrals:{name}'))
        chk(f'refer a friend: admin page {name}', r.status_code == 200, info)
    transaction.set_rollback(True)
from apps.client_share.models import ClientLink
chk('everything rolled back', not User.objects.filter(username__contains=tag).exists() and not ClientLink.objects.filter(label__contains=tag).exists())
print('END')
PY
)
echo "$OUT" | grep -E '^(PASS|FAIL|END|     |STEP|[A-Za-z_.]+(Error|Exception|DoesNotExist))' | sed -E 's/[^ ]+@[^ ]+/…@…/g' | cut -c1-240
echo "$OUT" | grep -q '^END' && ! echo "$OUT" | grep -q '^FAIL' || { echo "$OUT" | grep -E '^  File' | grep -v site-packages | tail -4 | cut -c1-160; echo "STOP: the check did not pass"; exit 1; }
echo "DONE"
