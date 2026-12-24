#!/usr/bin/env bash
# READ-ONLY: how many stones on sale match the starting choice of the "4Cs" part of the new home page,
# and which starting choice would find more. Database SELECTs only, numbers only. Changes nothing.
set -uo pipefail
for kind in -dev _production; do
  DIR=$(pm2 jlist | KIND=$kind python3 -c "
import json,os,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith(os.environ['KIND'])),''))")
  echo "== site $kind"
  cd "$DIR" || { echo "folder not found"; continue; }
  PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
  nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PYEOF'
from collections import Counter
from apps.labgrowndiamond.models import LabGrownDiamond
from apps.naturaldiamond.models import NaturalDiamond

CUTS = ['round', 'oval', 'emerald', 'princess', 'cushion', 'pear', 'marquise', 'radiant', 'heart', 'asscher']
CARATS = [0.3, 0.5, 0.7, 0.9, 1, 1.25, 1.5, 2, 2.5, 3]
COLOURS, CLARITIES = list('DEFGHIJ'), ['VVS1', 'VVS2', 'VS1', 'VS2', 'SI1']
for name, model in (('natural', NaturalDiamond), ('lab-grown', LabGrownDiamond)):
    sale = model.objects.filter(is_approved=True, supplier__is_approved=True, supplier__is_blacklisted=False).exclude(availability='NO').order_by()
    white = sale.filter(color__in=COLOURS, clarity__in=CLARITIES)
    print(name, '| on sale', sale.count(), '| 2.00 ct, G, VS1 per shape:',
          {c: white.filter(shape__istartswith=c, carat__gte=1.8, carat__lte=2.2, color='G', clarity='VS1').count() for c in CUTS})
    best = Counter()
    for carat, colour, clarity in white.filter(shape__iexact='round').values_list('carat', 'color', 'clarity').iterator(chunk_size=5000):
        for c in CARATS:
            if carat and c * 0.9 <= float(carat) <= c * 1.1:
                best[(c, colour, clarity)] += 1
    print('  round, best starting choices:', best.most_common(12))
    print('  round, 1 ct and more:', [b for b in best.most_common() if b[0][0] >= 1][:12])
    print('  shape words:', list(sale.values_list('shape', flat=True).distinct()[:40]))
PYEOF
done
