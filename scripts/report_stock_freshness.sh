#!/usr/bin/env bash
# Read-only: how fresh is the stock on sale, and how many mails did the stock reminders send?
#   report_stock_freshness.sh APP_DIR
# Only counts are read from the database; nothing is changed and no outside address is asked.
set -euo pipefail
cd "$1"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
echo "## Stock freshness and stock mails (folder runs $(git rev-parse --short=8 HEAD))"
"$PY" manage.py shell 2>&1 <<'PYEOF' | grep -E "^KJ|Error" || true
import collections
from datetime import timedelta
from django.db.models import Count, Max, Min, Q
from django.utils import timezone
def run():
    from apps.bulkupload.models import ScheduledUpload, BulkUploadLog
    from apps.naturaldiamond.models import NaturalDiamond
    from apps.labgrowndiamond.models import LabGrownDiamond
    from apps.mails_notifications.models import EmailLog, SupplierZeroStockFollowup, AdminMailSetting
    from apps.usermanagement.models import Supplier
    now = timezone.now()
    names = dict(Supplier.objects.values_list('pk', 'company_name'))
    models = {'ND': NaturalDiamond, 'LGD': LabGrownDiamond}
    plans = collections.defaultdict(list)
    for s in ScheduledUpload.objects.filter(is_active=True).only('pk', 'supplier_id', 'diamond_type', 'upload_source', 'created_at', 'last_run_at'):
        plans[(s.supplier_id, s.diamond_type)].append(s)
    good = {(r['supplier_id'], r['diamond_type']): r['last'] for r in BulkUploadLog.objects.filter(status__in=('SUCCESS', 'PARTIAL_SUCCESS')).values('supplier_id', 'diamond_type').annotate(last=Max('created_at'))}
    for kind, model in models.items():
        live = model.objects.filter(is_approved=True, availability='YES')
        rows = {r['supplier_id']: r for r in live.values('supplier_id').annotate(n=Count('pk'), old=Min('updated_at'), new=Max('updated_at'),
                 d3=Count('pk', filter=Q(updated_at__lt=now - timedelta(days=3))), d30=Count('pk', filter=Q(updated_at__lt=now - timedelta(days=30))))}
        groups = collections.defaultdict(lambda: [0, 0, 0, 0])
        for sid, r in rows.items():
            srcs = {s.upload_source for s in plans.get((sid, kind), [])}
            g = 'link (API/Google Sheet)' if srcs & {'api', 'googlesheet'} else 'file (FTP)' if srcs else 'no automatic update'
            for i, v in enumerate((1, r['n'], r['d3'], r['d30'])): groups[g][i] += v
        for g, (a, b, c, d) in sorted(groups.items()):
            print(f'KJ {kind} {g}: {a} suppliers, {b} stones on sale, not refreshed for 3+ days: {c}, for 30+ days: {d}')
        for (sid, k), ss in sorted(plans.items()):
            if k != kind: continue
            srcs = sorted({s.upload_source for s in ss}); r = rows.get(sid); last = good.get((sid, kind))
            days = (now - last).days if last else None
            if set(srcs) & {'api', 'googlesheet'} and r and (r['d3'] or days is None or days > 2):
                print(f"KJ   link not fresh: {names.get(sid)} | {kind} | {srcs} | on sale {r['n']} | old 3+ {r['d3']} | old 30+ {r['d30']} | last good update {days} days ago | oldest {r['old']:%d %b %Y}")
            if not r and not model.objects.filter(supplier_id=sid).exists():
                print(f"KJ   no stock but update still on: {names.get(sid)} | {kind} | {srcs} | {len(ss)} updates | last good {days} days ago")
    print('KJ mails of the last 14 days:')
    since = now - timedelta(days=14)
    for r in EmailLog.objects.filter(created_at__gte=since, email_type__in=('SUPPLIER_ZERO_STOCK_FOLLOWUP', 'STOCK_SYNC_ERROR', 'STOCK_SYNC_ERROR_ADMIN', 'SUPPLIER_STOCK_REMINDER', 'STOCK_SYNC_SUCCESS')).values('email_type', 'status').annotate(n=Count('pk'), p=Count('recipient_email', distinct=True)).order_by('email_type'):
        print(f"KJ   {r['email_type']} {r['status']}: {r['n']} mails to {r['p']} people")
    owner = {}
    for sid, mail in Supplier.objects.exclude(userprofile__user__email='').values_list('pk', 'userprofile__user__email'):
        owner.setdefault((mail or '').lower(), []).append(sid)
    for t in ('SUPPLIER_ZERO_STOCK_FOLLOWUP', 'STOCK_SYNC_ERROR', 'STOCK_SYNC_SUCCESS'):
        for r in EmailLog.objects.filter(created_at__gte=since, email_type=t).values('recipient_email').annotate(n=Count('pk'), last=Max('created_at')).order_by('-n')[:25]:
            for sid in owner.get((r['recipient_email'] or '').lower(), [None]):
                have = {k: m.objects.filter(supplier_id=sid).count() for k, m in models.items()} if sid else {}
                on = {k: len(v) for (x, k), v in plans.items() if x == sid}
                bad = BulkUploadLog.objects.filter(supplier_id=sid, status='ERROR').order_by('-pk').values_list('errors', flat=True).first() if sid else ''
                print(f"KJ   {t}: {r['n']} mails | {names.get(sid)} | last {r['last']:%d %b %H:%M} | stones in the account {have} | updates on {on} | newest problem: {str(bad)[-170:]}")
    print('KJ all mails of the last 14 days by kind (sent / failed):')
    for r in EmailLog.objects.filter(created_at__gte=since).values('email_type').annotate(s=Count('pk', filter=Q(status='SENT')), f=Count('pk', filter=Q(status='FAILED'))).order_by('-s')[:14]:
        print(f"KJ   {r['email_type']}: {r['s']} / {r['f']}")
    why = collections.Counter((e or '')[:110] for e in EmailLog.objects.filter(created_at__gte=since, status='FAILED').values_list('error_message', flat=True))
    for text, k in why.most_common(5): print('KJ   why failed:', k, 'x', text)
    from apps.mails_notifications.models import Notification
    print('KJ suppliers who deleted stock in the last 90 days:')
    for x in Notification.objects.filter(created_at__gte=now - timedelta(days=90), is_admin_notification=True, message__icontains='delet').filter(Q(title__icontains='bulk') | Q(message__icontains='diamonds')).order_by('-pk')[:40]:
        print('KJ  ', f'{x.created_at:%d %b %H:%M}', x.title[:70], '|', x.message[:170].replace(chr(10), ' '))
    from apps.bulkupload.models import BulkUploadStaging
    print('KJ updates that only add (never remove):')
    for u in ScheduledUpload.objects.filter(is_active=True).exclude(action='replace'):
        m = models[u.diamond_type]; mine = m.objects.filter(supplier_id=u.supplier_id, availability='YES')
        old = set(mine.filter(updated_at__lt=now - timedelta(days=3)).values_list('supplier_stock_no', flat=True))
        wait = BulkUploadStaging.objects.filter(supplier_id=u.supplier_id, diamond_type=u.diamond_type)
        text = ' '.join(str(x.__dict__) for x in wait.order_by('-pk')[:400])
        last = BulkUploadLog.objects.filter(supplier_id=u.supplier_id).order_by('-pk').first()
        print('KJ  ', names.get(u.supplier_id), u.upload_source, u.frequency, u.action, '| on sale', mine.count(), '| not in the list for 3+ days', len(old), '| of these waiting with a problem', sum(1 for x in old if x and f"'{x}'" in text), '| waiting rows', wait.count(), '| last run', last and {k: v for k, v in last.__dict__.items() if k in ('status', 'stock_added', 'stock_removed', 'total_records', 'successful_records', 'failed_records', 'created_at')})
        print('KJ   runs per day:', BulkUploadLog.objects.filter(supplier_id=u.supplier_id, created_at__gte=now - timedelta(days=1)).count(), '| oldest', sorted(mine.filter(supplier_stock_no__in=old).values_list('updated_at', flat=True))[:1])
    print('KJ after a deletion of all stock:')
    for x in Notification.objects.filter(created_at__gte=now - timedelta(days=30), notification_type='SUPPLIER_BULK_DELETE', supplier__isnull=False).order_by('supplier_id', 'message', '-pk'):
        key = (x.supplier_id, x.message)
        if key == globals().get('_k'): continue
        globals()['_k'] = key
        kind = 'LGD' if 'Lab' in x.title else 'ND'
        logs = BulkUploadLog.objects.filter(supplier_id=x.supplier_id, created_at__gt=x.created_at)
        first = logs.filter(status__in=('SUCCESS', 'PARTIAL_SUCCESS')).order_by('pk').first()
        mails = EmailLog.objects.filter(created_at__gt=x.created_at, email_type__in=('STOCK_SYNC_SUCCESS', 'STOCK_SYNC_ERROR'), recipient_email__iexact=x.supplier.userprofile.user.email)
        print('KJ  ', x.supplier.company_name, kind, f'deleted {x.created_at:%d %b %H:%M}', '| runs after', logs.count(), '| first good run', first and f'{first.created_at:%d %b %H:%M}', '| stones on sale now', models[kind].objects.filter(supplier_id=x.supplier_id, availability='YES').count(), '| mails after', mails.count(), '| updates on', len(plans.get((x.supplier_id, kind), [])), sorted({y.created_at.strftime('%d %b') for y in ScheduledUpload.objects.filter(supplier_id=x.supplier_id, is_active=True, diamond_type=kind)}))
    f = SupplierZeroStockFollowup.objects
    print('KJ reminder series:', f.count(), 'suppliers;', 'answered:', f.exclude(supplier_response='').exclude(supplier_response=None).count(), '; longest rounds:', list(f.order_by('-cycle_count').values_list('cycle_count', flat=True)[:12]))
    for x in f.select_related('supplier').order_by('-cycle_count')[:15]:
        sid = x.supplier_id; before = BulkUploadLog.objects.filter(supplier_id=sid, status__in=('SUCCESS', 'PARTIAL_SUCCESS')).count()
        print(f"KJ   {names.get(sid)} | no stock since {x.zero_stock_since:%d %b %Y} | round {x.cycle_count} | had good uploads before: {before} | updates still on: {sum(len(v) for (s, k), v in plans.items() if s == sid)}")
    print('KJ setting:', list(AdminMailSetting.objects.filter(email_type__in=('SUPPLIER_ZERO_STOCK_FOLLOWUP', 'STOCK_SYNC_ERROR')).values()))
run()
PYEOF
