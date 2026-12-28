#!/usr/bin/env bash
# Read-only: accounts that have far fewer stones on the website than their last list had, and why.
#   report_stock_gap.sh APP_DIR STONES
# Only counts and the reasons saved with each upload are read; nothing is changed, no outside address is asked.
set -euo pipefail
cd "$1"
export STONES="$2"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
echo "## Stones left out of stock lists (folder runs $(git rev-parse --short=8 HEAD))"
"$PY" manage.py shell 2>&1 <<'PYEOF' | grep -E "^KJ|Error" || true
import collections, os, re
from django.db.models import Count, Q
def run():
    from apps.bulkupload.models import BulkUploadLog, BulkUploadStaging, ScheduledUpload
    from apps.naturaldiamond.models import NaturalDiamond
    from apps.labgrowndiamond.models import LabGrownDiamond
    from apps.usermanagement.models import Supplier
    stones = int(os.environ['STONES'])
    names = dict(Supplier.objects.values_list('pk', 'company_name'))
    models = {'ND': NaturalDiamond, 'LGD': LabGrownDiamond}
    have = {}
    for kind, model in models.items():
        for r in model.objects.values('supplier_id').annotate(n=Count('pk'), sale=Count('pk', filter=Q(is_approved=True, availability='YES'))).order_by():
            have[(r['supplier_id'], kind)] = (r['n'], r['sale'])
    clean = lambda text: re.sub(r'\?.*|//[^/@]*@', '#', str(text or ''))[:70]
    plain = lambda text: re.sub(r"\d[\d.,]*", '#', str(text))[:150]
    def reasons(rows):
        c = collections.Counter()
        for issues in rows:
            seen = {f"{i.get('field')}: {plain(i.get('message'))}" for i in (issues or []) if isinstance(i, dict)}
            c.update(seen)
        return c
    def details(sid, kind, count=8):
        s = Supplier.objects.get(pk=sid)
        n, sale = have.get((sid, kind), (0, 0))
        print(f"KJ == {names.get(sid)} (no. {sid}) | {kind} | stones {n}, on sale {sale} | approved supplier {s.is_approved} | auto approve {getattr(s, 'auto_approve_stock', '?')} | first stock checked {getattr(s, 'first_stock_verified', '?')}")
        for u in ScheduledUpload.objects.filter(supplier_id=sid, diamond_type=kind):
            print(f"KJ    automatic update: {u.upload_source} {u.frequency} {u.action} | on {u.is_active} | last run {u.last_run_at}")
        for log in BulkUploadLog.objects.filter(supplier_id=sid, diamond_type=kind).order_by('-pk')[:count]:
            left = BulkUploadStaging.objects.filter(upload_log=log).count()
            print(f"KJ    {log.created_at:%d %b %H:%M} | {log.upload_source} | {log.action} | {clean(log.file_name)} | {log.status} | new {log.stock_added} removed {log.stock_removed} | rows with a problem {len(log.errors or [])} | kept for correction {left} | {log.approval_status}")
        last = BulkUploadLog.objects.filter(supplier_id=sid, diamond_type=kind).order_by('-pk').first()
        worst = max(BulkUploadLog.objects.filter(supplier_id=sid, diamond_type=kind).order_by('-pk')[:count], key=lambda l: len(l.errors or []), default=None)
        for log in dict.fromkeys(x for x in (last, worst) if x):
            c = reasons([e.get('issues') for e in (log.errors or []) if isinstance(e, dict)])
            for text, k in c.most_common(8): print(f"KJ      {log.created_at:%d %b %H:%M} reason {k} x {text}")
            row = BulkUploadStaging.objects.filter(upload_log=log).first()
            if row: print('KJ      columns of a row left out:', [str(k)[:24] for k in (row.raw_data or {})][:60])
    print(f'KJ accounts with exactly {stones} stones of one kind:')
    for (sid, kind), (n, sale) in sorted(have.items()):
        if n == stones: details(sid, kind)
    print('KJ last upload of an account that left out many stones (50 or more, and more than half):')
    lost = collections.Counter({r['upload_log_id']: r['k'] for r in BulkUploadStaging.objects.filter(upload_log__is_current=True).values('upload_log_id').annotate(k=Count('pk')).order_by()})
    logs = BulkUploadLog.objects.in_bulk(list(lost))
    for pk, k in lost.most_common():
        log = logs[pk]; n = have.get((log.supplier_id, log.diamond_type), (0, 0))[0]
        if k >= 50 and k > n:
            c = reasons(BulkUploadStaging.objects.filter(upload_log_id=pk).values_list('error_details', flat=True)[:3000])
            print(f"KJ   {names.get(log.supplier_id)} | {log.diamond_type} | {log.created_at:%d %b %H:%M} {log.upload_source} {log.action} | left out {k} | stones now {n} | {c.most_common(2)}")
run()
PYEOF
