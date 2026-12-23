#!/usr/bin/env bash
# DEVELOPMENT only: opens the wishlist, pair, hallmark, certificate, landing page and gold rate features with the development stock as temporary users and rolls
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
# The nightly certificate check does not run by itself on development: one real run (low priority, own tables only)
S=$(date +%s); timeout 900 nice -n 15 "$PY" manage.py check_certificates --again 2>/dev/null | tail -1; echo "certificate check: $(( $(date +%s) - S )) s"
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

from django.core.cache import cache
cache_clear = cache.clear

def opened(c, method, url, *a, **k):
    t = time.time()
    r = getattr(c, method)(url, *a, **k)
    return r, (r.content.decode(errors='replace') if not r.streaming else ''), f'{r.status_code}, {time.time() - t:.2f}s'

with transaction.atomic():
    dealer, customer, admin, sub = person('dealer', 1), person('enduser', 3), person('superadmin', 4, staff=True), person('subadmin', 5)
    visitor = lambda n: Client(HTTP_HOST='testserver', REMOTE_ADDR=f'10.0.1.{n}', HTTP_ACCEPT='text/html', secure=True)
    from apps.access.models import AccessSettings
    from apps.cart_wishlist.models import SharedWishlist, Wishlist, WishlistItem
    from apps.new_jewellery.models import Jewellery, shop_listing_q
    from apps.cart_wishlist.alert_rules import StockBook

    def on_sale(model, n):
        return list(model.objects.filter(is_approved=True, availability='YES', supplier__is_approved=True, price_usd__gt=0)
                    .select_related('supplier').order_by('-pk')[:n])

    # ---- share my wishlist
    stones = on_sale(NaturalDiamond, 2) + on_sale(LabGrownDiamond, 2)
    pieces = list(Jewellery.objects.filter(shop_listing_q(), is_approved=True, is_active=True).select_related('supplier')[:2])
    wishlist, _ = Wishlist.objects.get_or_create(userprofile=dealer.userprofile)
    for x in stones + pieces:
        WishlistItem.objects.create(wishlist=wishlist, content_type=ContentType.objects.get_for_model(x), object_id=x.pk)
    c = client(dealer)
    r, html, info = opened(c, 'get', reverse('view-wishlist'))
    chk('wishlist: the share button is there', r.status_code == 200 and reverse('wishlist-share') in html, info)
    c.post(reverse('wishlist-share'), {'title': 'Check list'})
    link = SharedWishlist.objects.filter(user=dealer).first()
    chk('wishlist: the link is created', link is not None)
    if link:
        page = reverse('shared-wishlist', args=[link.token])
        r, html, info = opened(visitor(1), 'get', page)
        chk('wishlist: a visitor sees the page', r.status_code == 200 and 'Check list' in html, f'{info}, {len(stones)} stones, {len(pieces)} pieces')
        secret = {str(v) for x in stones + pieces for v in (getattr(x, 'supplier_stock_no', ''), getattr(x, 'stock_id', ''),
                  x.supplier.company_name if x.supplier else '') if v and len(str(v)) > 4} | {dealer.email, dealer.username}
        chk('wishlist: no supplier, stock number or address of the owner', sum(v in html for v in secret) == 0, f'{len(secret)} looked for')
        chk('wishlist: search engines are kept out', 'noindex' in r.get('X-Robots-Tag', '') and 'no-store' in r.get('Cache-Control', ''))
        got = []
        for item in WishlistItem.objects.filter(wishlist=wishlist)[:4]:
            t = time.time(); r = visitor(2).get(reverse('shared-wishlist-photo', args=[link.token, item.pk])) 
            got.append(f'{r.status_code} {len(r.content) // 1024} KB {time.time() - t:.1f}s')
        chk('wishlist: pictures are copies', all(g.startswith('200') or g == '-' for g in got), '; '.join(got))
        c.post(reverse('wishlist-share-stop'))
        r = visitor(3).get(page)
        chk('wishlist: a stopped link is closed', r.status_code == 404 and 'Check list' not in r.content.decode(), str(r.status_code))

    # ---- a matching pair
    for model, kind in ((NaturalDiamond, 'natural'), (LabGrownDiamond, 'lab-grown')):
        free = [x for x in on_sale(model, 40)]
        times, most, names = [], 0, 0
        c = client(customer)
        for x in free[:12]:
            r, _, info = opened(c, 'get', reverse('matching-pair', args=[x.product_id]))
            times.append(float(info.split(', ')[1][:-1]))
            if r.status_code == 200:
                text = r.json()['html']; most = max(most, text.count('Both together'))
                names += bool(x.supplier.company_name and len(x.supplier.company_name) > 5 and x.supplier.company_name in text)
        chk(f'pair {kind}: the search answers, names no supplier', bool(free) and names == 0 and max(times) < 3,
            f'{len(times)} searches, up to {most} suggestions, slowest {max(times or [0]):.2f}s')
        if free:
            r, html, info = opened(c, 'get', reverse('single-diamond-details', args=[free[0].product_id]))
            chk(f'pair {kind}: the button is on the diamond page', r.status_code == 200 and 'Find a matching pair' in html, info)
            chk(f'pair {kind}: closed for visitors', visitor(4).get(reverse('matching-pair', args=[free[0].product_id])).status_code == 401)

    # ---- BIS hallmark
    from apps.new_jewellery import hallmark
    piece = next((p for p in Jewellery.objects.filter(shop_listing_q(), is_approved=True, is_active=True, pricing_mode='fixed')[:200]
                  if p.is_one_off_piece and p.specified_karat in hallmark.BIS_KARATS), None)
    a = client(admin)
    if piece is None:
        print('     hallmark: no ready 14K / 18K piece on development, only the entry is tried')
        piece = Jewellery.objects.filter(shop_listing_q(), is_approved=True, is_active=True).first()
    if piece:
        hallmark.set_hallmark(piece, 'yes', 'KJ7Q4Z'); piece.save()
        url, buyer = piece.get_absolute_url(), client(customer)
        r, html, info = opened(buyer, 'get', url)
        chk('hallmark: not shown before the check', r.status_code == 200 and 'KJ7Q4Z' not in html, info)
        r, html, info = opened(a, 'get', reverse('show-jewellery', args=[piece.product_id]))
        chk('hallmark: the admin sees the entry', r.status_code == 200 and 'KJ7Q4Z' in html, info)
        a.post(reverse('kahaanadmin-jewellery-hallmark', args=[piece.pk]), {'decision': 'confirm', 'huid': 'KJ7Q4Z'})
        piece = Jewellery.objects.get(pk=piece.pk)
        cache_clear()
        html = buyer.get(url).content.decode()
        chk('hallmark: shown exactly when it can be confirmed', ('KJ7Q4Z' in html) == bool(piece.shown_hallmark), 'confirmed' if piece.shown_hallmark else 'refused')
        r, html, info = opened(a, 'get', reverse('kahaanadmin-jewellery-view'), {'hallmark': 'waiting'})
        chk('hallmark: the admin list filter opens', r.status_code == 200, info)

    # ---- certificate numbers
    from apps.certificate_checks.models import CertificateCheckRun, CertificateFinding
    from django.db.models import Count
    run = CertificateCheckRun.objects.filter(pk=1).first()
    print('     checked:', run.stones if run else 0, 'stones;', dict(CertificateFinding.objects.values_list('problem').annotate(n=Count('pk')).order_by()),
          dict(CertificateFinding.objects.filter(problem='format').values_list('reason').annotate(n=Count('pk')).order_by()))
    # the usual shapes of the unusual numbers (digits shown as 9, letters as A), to see that the rules fit
    import re as _re
    from collections import Counter as _Counter
    from apps.saved_searches.services import MODELS as _MODELS
    shapes = _Counter()
    for kind, model in _MODELS.items():
        found = dict(CertificateFinding.objects.filter(problem='format', kind=kind).values_list('stone_id', 'reason'))
        for pk, cert, number in model.objects.filter(pk__in=list(found)).values_list('pk', 'certificate', 'report_number'):
            shapes[found[pk], kind, (cert or '-')[:8], _re.sub('[A-Za-z]', 'A', _re.sub(r'\d', '9', str(number)))[:24]] += 1
    for (reason, kind, cert, shape), n in shapes.most_common(30):
        print(f'     {n:5} {reason:11} {kind:4} {cert:8} {shape}')
    for show in ('several', 'single', 'format'):
        r, html, info = opened(a, 'get', reverse('certificate_checks'), {'show': show})
        chk(f'certificates {show}: the page opens', r.status_code == 200 and 'Certificate Numbers' in html, info)
    chk('certificates: closed for buyers and a sub-admin without the right', all(client(u).get(reverse('certificate_checks')).status_code in (302, 403) for u in (customer, sub)))

    # ---- landing pages
    from apps.seo_management.models import LandingPage
    from apps.seo_management import landing_pages as rules
    r, html, info = opened(a, 'get', '/seo/stock-pages/')
    chk('landing pages: the list opens', r.status_code == 200, info)
    for address in ('/natural-diamonds/round/?carat_min=0.3&carat_max=1', '/labgrown-diamonds/oval/?carat_min=1'):
        r = a.post('/seo/stock-pages/add/', {'stones': address, 'slug': f'check-{tag}-{address[1]}'})
        p = LandingPage.objects.order_by('-pk').first()
        ok = r.status_code == 302 and p is not None and tag in p.slug
        chk('landing pages: a draft is saved and not public', ok and visitor(5).get(p.get_absolute_url()).status_code == 404, address.split('?')[0])
        if not ok: continue
        a.post(f'/seo/stock-pages/{p.pk}/publish/', {'publish': '1'})
        cache_clear()
        r, html, info = opened(visitor(6), 'get', p.get_absolute_url())
        n = rules.live_count(p)
        chk('landing pages: public, no price for visitors', r.status_code == 200 and f'<strong>{n}</strong>' in html and 'data-row-id' not in html
            and ('noindex' in r.get('X-Robots-Tag', '')) == (n < rules.MIN_STONES), f'{info}, {n} stones')
        r, html, info = opened(client(customer), 'get', p.get_absolute_url())
        chk('landing pages: a buyer sees the page', r.status_code == 200, info)

    # ---- the gold rate page is off
    from apps.payment.public_gold_rate import todays_rate
    chk('gold rate: off and not found', visitor(7).get(reverse('gold-rate-today')).status_code == 404)
    r, html, info = opened(a, 'get', reverse('gold_rate_page_preview'))
    chk('gold rate: the Super Admin sees the preview', r.status_code == 200, f"{info}, rate {'available' if todays_rate() else 'not available'}")
    a.post(reverse('gold_rate_page_switch'), {'show': '1'})
    r, html, info = opened(visitor(8), 'get', reverse('gold-rate-today'))
    chk('gold rate: opens after switching on', r.status_code == 200, info)
    a.post(reverse('gold_rate_page_switch'), {'show': '0'})
    chk('gold rate: gone after switching off', visitor(9).get(reverse('gold-rate-today')).status_code == 404)
    transaction.set_rollback(True)
from apps.payment.public_gold_rate import page_is_on
from apps.seo_management.models import LandingPage
cache_clear()
chk('everything rolled back', not User.objects.filter(username__contains=tag).exists() and not page_is_on() and not LandingPage.objects.filter(slug__contains=tag).exists())
print('END')
PY
)
echo "$OUT" | grep -E '^(PASS|FAIL|END|     |STEP|[A-Za-z_.]+(Error|Exception|DoesNotExist))' | sed -E 's/[^ ]+@[^ ]+/…@…/g' | cut -c1-240
echo "$OUT" | grep -q '^END' && ! echo "$OUT" | grep -q '^FAIL' || { echo "$OUT" | grep -E '^  File' | grep -v site-packages | tail -4 | cut -c1-160; echo "STOP: the check did not pass"; exit 1; }
echo "DONE"
