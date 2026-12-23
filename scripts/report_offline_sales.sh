#!/usr/bin/env bash
# READ-ONLY: checks that every paid offline order also has its offline-sale record, on both sites.
# Database SELECTs only; prints counts and order numbers, no customer details. Changes nothing.
set -uo pipefail
for kind in -dev _production; do
  DIR=$(pm2 jlist | KIND=$kind python3 -c "
import json,os,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith(os.environ['KIND'])),''))")
  echo "== site $kind"
  cd "$DIR" || { echo "folder not found"; continue; }
  PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
  nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PYEOF'
from django.db.models import Sum
from apps.finance.models import OfflineSale
from apps.ordermanagement.models import Order
orders = Order.objects.filter(sales_channel='OFFLINE', payment_status='paid')
linked = set(OfflineSale.objects.exclude(order=None).values_list('order_id', flat=True))
notes = ' '.join(n or '' for n in OfflineSale.objects.values_list('notes', flat=True))
missing = [o for o in orders.only('id', 'order_number', 'created_at', 'status') if o.id not in linked and f"Order #{o.order_number} " not in notes + ' ']
print(f"paid offline orders: {orders.count()} | offline sales: {OfflineSale.objects.count()} | offline orders without a sale record: {len(missing)}")
for o in missing[:40]:
    print(f"- {o.order_number} | {o.created_at:%Y-%m-%d} | {o.status}")
PYEOF
done
