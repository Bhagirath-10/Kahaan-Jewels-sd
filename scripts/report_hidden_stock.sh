#!/usr/bin/env bash
# READ-ONLY: which stones are off sale because nobody confirmed them, since when and why; and why imports stop halfway.
# Reads the database (SELECT only) and the process manager's log. Changes nothing. Usage: report_hidden_stock.sh APP_DIR
set -uo pipefail
APP_DIR="${1:?APP_DIR}"; cd "$APP_DIR" || exit 1
PY=""
for c in "$APP_DIR/venv/bin/python" "$APP_DIR/.venv/bin/python" "$APP_DIR/env/bin/python"; do [ -x "$c" ] && PY="$c" && break; done
if [ -z "$PY" ]; then
  PY=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys,os
for p in json.load(sys.stdin):
    i=p['pm2_env'].get('exec_interpreter','')
    if os.path.sep in i and 'python' in i and p['pm2_env'].get('pm_cwd','').rstrip('/')==os.environ['D'].rstrip('/'): print(i); break" D="$APP_DIR" 2>/dev/null)
fi
PY="${PY:-python3}"
REDIS_PORT=1 nice -n 19 "$PY" manage.py shell <<'PYEOF' 2>&1 | grep -v "objects imported"
import re
from collections import Counter
from datetime import timedelta
from django.db.models import Count, Max, Min
from django.utils import timezone
from apps.bulkupload.models import BulkUploadLog, ScheduledUpload
from apps.bulkupload.stock_age import HIDDEN, ON_SALE, model_of
now = timezone.now()
t = lambda d: d and timezone.localtime(d).strftime('%d %b %H:%M:%S')
def words(errs):
    try: m = str(errs[0]['issues'][0]['message'])
    except Exception: m = str(errs or '')
    m = re.sub(r'https?://\S+', '(link)', m)
    return re.sub(r'(?i)(key|token|secret|pass\w*)(\W{0,3}[=:]\W*)\S+', r'\1\2…', m)[:230]
print('now', t(now), 'IST')
for kind in ('ND', 'LGD'):
    stones = model_of(kind).objects
    print('##', kind, '| on sale', stones.filter(ON_SALE).count(), '| hidden', stones.filter(HIDDEN).count())
    rows = stones.filter(HIDDEN).values('supplier_id', 'supplier__company_name', 'upload_source').annotate(n=Count('pk'), first=Min('hidden_old_at'), last=Max('hidden_old_at'), c0=Min('confirmed_at'), c1=Max('confirmed_at')).order_by('-n')
    for r in rows[:20]:
        left = stones.filter(ON_SALE, supplier_id=r['supplier_id']).count()
        print(f"- {r['supplier__company_name']} | {r['upload_source']} | hidden {r['n']} from {t(r['first'])} to {t(r['last'])} | last confirmed {t(r['c0'])} to {t(r['c1'])} | still on sale {left}")
        for u in ScheduledUpload.objects.filter(supplier_id=r['supplier_id'], is_active=True):
            print(f"    update {u.pk} {u.diamond_type} {u.upload_source} {u.frequency} {u.action}")
            for l in BulkUploadLog.objects.filter(schedule=u).order_by('-created_at')[:5]:
                print(f"      {t(l.created_at)} {l.status} added {l.stock_added} removed {l.stock_removed} | {words(l.errors)}")
from apps.bulkupload.stock_age import _link_days, _running_links, stones_of_link
from apps.bulkupload.models import InventorySettings
lim = InventorySettings.get_solo(); total = 0
print('## stones that the 3-day rule would take off sale at its next run')
for u in _running_links().select_related('supplier'):
    old = stones_of_link(u).filter(ON_SALE, confirmed_at__lt=now - timedelta(days=_link_days(u, lim)))
    n = old.count()
    if not n: continue
    total += n
    logs = BulkUploadLog.objects.filter(schedule=u)
    print(f"- {u.supplier.company_name} | update {u.pk} {u.diamond_type} {u.upload_source} {u.frequency} {u.action} | {n} stones, last confirmed {t(old.aggregate(m=Max('confirmed_at'))['m'])} | runs of the last 3 days {dict(Counter(logs.filter(created_at__gte=now - timedelta(days=3)).values_list('status', flat=True)))} | empty since {t(u.empty_since)}")
    for l in logs.order_by('-created_at')[:9]:
        print(f"      #{l.pk} {t(l.created_at)} {l.status} added {l.stock_added} removed {l.stock_removed} | {words(l.errors)[:150]}")
print('   total', total)
begin = lim.old_stock_started + timedelta(days=lim.start_days)
print('## second part of the rule, from', t(begin), '| unconfirmed for', lim.ask_days, 'days: on request |', lim.hide_days, 'days: off sale')
for kind in ('ND', 'LGD'):
    on = model_of(kind).objects.filter(ON_SALE)
    gone, ask = on.filter(confirmed_at__lt=begin - timedelta(days=lim.hide_days)), on.filter(confirmed_at__lt=begin - timedelta(days=lim.ask_days))
    print(f"   {kind}: on sale {on.count()} | off sale then without a confirmation {gone.count()} of {gone.values('supplier_id').distinct().count()} suppliers | on request or off sale {ask.count()} | confirmed since the start of the rule {on.filter(confirmed_at__gte=lim.old_stock_started).count()}")
    print('     by source', dict(Counter(gone.values_list('upload_source', flat=True))), '| most', Counter(gone.values_list('supplier__company_name', flat=True)).most_common(12))
print('## the updates whose imports were stopped, all runs of the last 3 days')
for pk in (336, 383, 361, 355, 85, 87, 95, 315, 370, 382):
    u = ScheduledUpload.objects.select_related('supplier').filter(pk=pk).first()
    if u: print('  ', pk, u.supplier.company_name, u.diamond_type, 'on' if u.is_active else 'off', dict(Counter(BulkUploadLog.objects.filter(schedule=u, created_at__gte=now - timedelta(days=3)).values_list('status', flat=True))), '| last good', t(BulkUploadLog.objects.filter(schedule=u, status__in=('SUCCESS', 'PARTIAL_SUCCESS')).aggregate(m=Max('created_at'))['m']), '| last error', next((words(l.errors)[:140] for l in BulkUploadLog.objects.filter(schedule=u, status='ERROR').order_by('-id')[:1]), None))
print('## imports that never finished, per hour of the last 2 days (IST)')
open_ = BulkUploadLog.objects.filter(status='IN_PROGRESS')
print('  ', dict(sorted(Counter(timezone.localtime(d).strftime('%d %Hh') for d in open_.filter(created_at__gte=now - timedelta(days=2)).values_list('created_at', flat=True)).items())))
print('   by update:', Counter(open_.filter(created_at__gte=now - timedelta(days=7)).values_list('schedule_id', flat=True)).most_common(12))
print('   by day:', dict(sorted(Counter(timezone.localtime(d).strftime('%m-%d') for d in open_.values_list('created_at', flat=True)).items())))
PYEOF
echo "## the programs"
pm2 jlist 2>/dev/null | python3 -c "
import json,sys,time
for p in json.load(sys.stdin):
    e=p['pm2_env']; print('  ', p['name'], e.get('status'), '| restarts', e.get('restart_time'), '| unstable', e.get('unstable_restarts'), '| up since', time.strftime('%d %b %H:%M', time.localtime((e.get('pm_uptime') or 0)/1000)), '| memory limit', e.get('max_memory_restart'), '| cron', e.get('cron_restart'), '| memory now', round(p['monit']['memory']/1048576), 'MB')"
echo "## why the timed program was restarted (last lines of the process manager)"
L="$HOME/.pm2/pm2.log"; [ -r "$L" ] && grep -iE "scheduler" "$L" | grep -v "production" | tail -40 | cut -c1-220
echo "## restarts because of the memory limit"; [ -r "$L" ] && grep -E "max-memory-restart|exceeds" "$L" | tail -14 | cut -c1-230; [ -r "$L" ] && echo "   per day:" $(grep -E "exceeds --max-memory" "$L" | cut -c1-10 | sort | uniq -c | tail -12 | awk '{print $2"="$1}')
echo "## stopped by the system for lack of memory"; { journalctl -k --since "-3 days" 2>/dev/null || dmesg -T 2>/dev/null; } | grep -iE "out of memory|oom-kill|killed process" | tail -8 | cut -c1-200
free -m | head -3; date
echo "HIDDEN STOCK DONE"
