#!/usr/bin/env bash
# Read-only: why the prices of a stock list are refused. For the accounts whose last list lost most of its
# stones through the price rule: the chosen columns, a few rows as they came, and since when.
#   report_stock_price.sh APP_DIR
set -euo pipefail
cd "$1"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
echo "## Prices refused in stock lists (folder runs $(git rev-parse --short=8 HEAD))"
"$PY" manage.py shell 2>&1 <<'PYEOF' | grep -E "^KJ|Error" || true
import collections, re
from datetime import timedelta
from django.db.models import Count
from django.utils import timezone
def run():
    from apps.bulkupload.models import BulkUploadLog, BulkUploadStaging, ScheduledUpload
    from apps.naturaldiamond.models import NaturalDiamond
    from apps.labgrowndiamond.models import LabGrownDiamond
    from apps.usermanagement.models import Supplier
    names = dict(Supplier.objects.values_list('pk', 'company_name'))
    models = {'ND': NaturalDiamond, 'LGD': LabGrownDiamond}
    word = re.compile(r'price|rate|amount|value|disc|rap|weight|carat|cts|total|net|stock', re.I)
    lost = {r['upload_log_id']: r['k'] for r in BulkUploadStaging.objects.filter(upload_log__is_current=True, upload_log__created_at__gte=timezone.now() - timedelta(days=30)).values('upload_log_id').annotate(k=Count('pk')).order_by()}
    for pk, k in sorted(lost.items(), key=lambda x: -x[1]):
        log = BulkUploadLog.objects.get(pk=pk); model = models[log.diamond_type]
        rows = BulkUploadStaging.objects.filter(upload_log=log)
        about = sum('does not match PRICE' in str(d) for d in rows.values_list('error_details', flat=True))
        if about < 20: continue
        print(f'KJ == {names.get(log.supplier_id)} | {log.diamond_type} | left out {k}, because of the price rule {about}')
        for u in ScheduledUpload.objects.filter(supplier_id=log.supplier_id, diamond_type=log.diamond_type):
            print(f'KJ    update set up {u.created_at:%d %b %Y}, changed {u.updated_at:%d %b %Y} | columns:', {a: b for a, b in (u.field_mapping or {}).items() if word.search(a) or word.search(str(b))})
        right = other = 0
        for raw, why in rows.values_list('raw_data', 'error_details'):
            try: fits = abs(float(raw['NET RATE']) * float(raw['WEIGHT']) - float(raw['TOTAL PRICE'])) <= max(0.01 * float(raw['TOTAL PRICE']), 0.05)
            except (KeyError, TypeError, ValueError): fits = False
            rest = [i for i in (why or []) if 'does not match PRICE' not in str(i) and 'Price is missing' not in str(i)]
            right += fits and not rest; other += bool(rest)
        print(f'KJ    with NET RATE as the price per carat {right} of these rows are right; {other} rows also have another problem')
        for r in rows.order_by('row_number')[:4]:
            print('KJ    left out:', {a: b for a, b in (r.raw_data or {}).items() if word.search(str(a))}, '|', [i.get('message') for i in (r.error_details or [])][:3])
        gaps = [abs(float(d['price_per_carat_usd_supplier']) * float(d['carat']) - float(d['price_usd_supplier'])) / float(d['price_usd_supplier']) * 100
                for d in model.objects.filter(supplier_id=log.supplier_id).values('price_per_carat_usd_supplier', 'carat', 'price_usd_supplier')
                if d['price_per_carat_usd_supplier'] and d['carat'] and d['price_usd_supplier']]
        print(f'KJ    saved stones {len(gaps)}: per carat x weight is the total for {sum(g <= 1 for g in gaps)}, biggest difference {max(gaps, default=0):.2f} %')
        for r in BulkUploadLog.objects.filter(supplier_id=log.supplier_id, diamond_type=log.diamond_type, created_at__gte=timezone.now() - timedelta(days=16)).order_by('pk').values_list('created_at', 'status', 'stock_added', 'stock_removed'):
            print(f'KJ    run {r[0]:%d %b %H:%M} {r[1]} new {r[2]} removed {r[3]}')
        for d in model.objects.filter(supplier_id=log.supplier_id).order_by('-updated_at')[:6]:
            print('KJ    saved:', {f.name: str(getattr(d, f.name)) for f in d._meta.fields if re.search(r'price|weight|discount|rap', f.name) and 'id' not in f.name})
        history = []
        for l in BulkUploadLog.objects.filter(supplier_id=log.supplier_id, diamond_type=log.diamond_type).order_by('pk').only('created_at', 'errors', 'stock_added', 'stock_removed', 'status', 'upload_source'):
            now = (l.upload_source, l.status, len(l.errors or []) // 100)
            if not history or history[-1][0] != now or l.stock_removed > 50 or l.stock_added > 50:
                history.append((now, f'{l.created_at:%d %b %H:%M} {l.upload_source} {l.status} new {l.stock_added} removed {l.stock_removed} problems {len(l.errors or [])}'))
        for _, text in history[-14:]: print('KJ    history:', text)
run()
PYEOF
