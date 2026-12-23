#!/usr/bin/env bash
# READ-ONLY: report numbers that hold a date, words, or a lab-grown number on a natural stone, on both sites,
# and which column the uploads took them from. Database SELECTs only; supplier ids, no names. Changes nothing.
set -uo pipefail
for kind in -dev _production; do
  DIR=$(pm2 jlist | KIND=$kind python3 -c "
import json,os,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith(os.environ['KIND'])),''))")
  echo "== site $kind"
  cd "$DIR" || { echo "folder not found"; continue; }
  PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
  nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PYEOF'
import re
from collections import Counter
from django.db.models import Count, Max, Min
from django.utils import timezone
from apps.bulkupload.models import BulkUploadLog, ScheduledUpload
from apps.labgrowndiamond.models import LabGrownDiamond
from apps.naturaldiamond.models import NaturalDiamond

DATE = r'^[0-9]{4}-[0-9]{2}-[0-9]{2}|^[0-9]{1,2}[/-][0-9]{1,2}[/-][0-9]{2,4}'
CASES = [('ND', NaturalDiamond, 'date', DATE), ('LGD', LabGrownDiamond, 'date', DATE), ('ND', NaturalDiamond, 'lab-grown number', r'^(IGI)? ?LG ?[0-9]{6,}')]
WORDS = r'^[A-Za-z /.-]+$'
suppliers = set()
for kind, model, what, pattern in CASES:
    rows = list(model.objects.filter(report_number__regex=pattern).order_by().values('supplier_id', 'availability', 'is_approved')
                .annotate(n=Count('pk'), numbers=Count('report_number', distinct=True), first=Min('created_at'), last=Max('created_at')).order_by('-n')[:12])
    print(f"{kind} {what}: {sum(r['n'] for r in rows)}")
    for r in rows:
        suppliers.add((r['supplier_id'], kind))
        print(f"  supplier {r['supplier_id']} | {r['n']} stones, {r['numbers']} different numbers | on sale {r['availability']} | approved {r['is_approved']} | added {timezone.localtime(r['first']):%d %b %H:%M} - {timezone.localtime(r['last']):%d %b %H:%M}")
for kind, model in (('ND', NaturalDiamond), ('LGD', LabGrownDiamond)):
    words = Counter()
    for number, n in model.objects.filter(report_number__regex=WORDS).order_by().values_list('report_number').annotate(n=Count('pk')).order_by('-n')[:15]:
        words[number] += n
    print(kind, 'words instead of a number:', dict(words))

def column(mapping):
    if not isinstance(mapping, dict): return '?'
    out = [str(v)[:40] for k, v in mapping.items() if k == 'report_number'] + [str(k)[:40] for k, v in mapping.items() if v == 'report_number']
    return ', '.join(out) or '(none)'

def others(mapping):
    if not isinstance(mapping, dict): return ''
    names = [str(x) for pair in mapping.items() for x in pair if isinstance(x, str)]
    return ', '.join(sorted({n[:30] for n in names if re.search(r'(?i)cert|report|lab|date', n)}))[:220]

for sid, kind in sorted(suppliers, key=str):
    print(f"supplier {sid} {kind} uploads:")
    for u in BulkUploadLog.objects.filter(supplier_id=sid, diamond_type=kind).order_by('-id')[:4]:
        print(f"  {timezone.localtime(u.created_at):%d %b %H:%M} {u.upload_source} {u.status} +{u.stock_added} | number taken from: {column(u.field_mapping)} | related: {others(u.field_mapping)}")
    for s in ScheduledUpload.objects.filter(supplier_id=sid, diamond_type=kind)[:4]:
        print(f"  schedule {s.upload_source} {s.frequency} active {s.is_active} | number taken from: {column(s.field_mapping)} | related: {others(s.field_mapping)}")
# natural stones whose number is also on a lab-grown stone (LG in front or not)
def digits(number):
    return re.sub(r'^(IGI)?LG(?=[0-9])', '', re.sub(r'[^A-Z0-9]', '', str(number).upper()))
usable = lambda d: d.isdigit() and 7 <= len(d) <= 10 and len(set(d)) > 2
grown = {}
for number, sid in LabGrownDiamond.objects.exclude(report_number=None).values_list('report_number', 'supplier_id').iterator(chunk_size=2000):
    d = digits(number)
    if usable(d): grown.setdefault(d, set()).add(sid)
both, totals = Counter(), Counter()
for number, sid, av, cert, ok in NaturalDiamond.objects.values_list('report_number', 'supplier_id', 'availability', 'certificate', 'is_approved').iterator(chunk_size=2000):
    totals[sid] += 1
    d = digits(number or '')
    if usable(d) and d in grown:
        both[sid, av, cert, ok, 'same supplier' if sid in grown[d] else 'another supplier'] += 1
print('ND stones whose number is also on a lab-grown stone:', sum(both.values()))
for (sid, av, cert, ok, who), n in both.most_common(15):
    print(f"  supplier {sid} | {n} of its {totals[sid]} natural stones | {av} | {cert} | approved {ok} | lab-grown at {who}")
for sid in (9, 161, 344):
    rows = NaturalDiamond.objects.filter(supplier_id=sid)
    print(f"supplier {sid}: {totals[sid]} natural stones | labs {dict(Counter(rows.values_list('certificate', flat=True)))} | sources {dict(Counter(rows.values_list('upload_source', flat=True)))}")
    prices = [float(p) for p in rows.exclude(price_per_carat_usd=None).values_list('price_per_carat_usd', flat=True)]
    if prices: print(f"  price per carat: lowest {min(prices):.0f}, middle {sorted(prices)[len(prices)//2]:.0f}, highest {max(prices):.0f}")
allp = sorted(float(p) for p in NaturalDiamond.objects.exclude(supplier_id__in=(9, 161, 344)).exclude(price_per_carat_usd=None).values_list('price_per_carat_usd', flat=True))
if allp: print(f"other natural stones, middle price per carat: {allp[len(allp)//2]:.0f}")
allg = sorted(float(p) for p in LabGrownDiamond.objects.exclude(price_per_carat_usd=None).values_list('price_per_carat_usd', flat=True))
if allg: print(f"lab-grown stones, middle price per carat: {allg[len(allg)//2]:.0f}")
PYEOF
done
