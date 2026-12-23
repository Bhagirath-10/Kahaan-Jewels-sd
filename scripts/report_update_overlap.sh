#!/usr/bin/env bash
# READ-ONLY: suppliers with several active automatic updates that each replace the whole stock of one diamond type,
# and whether these updates remove each other's stones. Database SELECTs only; supplier ids, no names, no addresses.
set -uo pipefail
for kind in -dev _production; do
  DIR=$(pm2 jlist | KIND=$kind python3 -c "
import json,os,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith(os.environ['KIND'])),''))")
  echo "== site $kind"
  cd "$DIR" || { echo "folder not found"; continue; }
  PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
  nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PYEOF'
import hashlib, json
from collections import Counter, defaultdict
from datetime import timedelta
from django.db.models import Count
from django.utils import timezone
from apps.bulkupload.models import BulkUploadLog, ScheduledUpload
from apps.labgrowndiamond.models import LabGrownDiamond
from apps.naturaldiamond.models import NaturalDiamond

def code(text):
    return hashlib.sha256(' '.join(str(text or '').split()).encode()).hexdigest()[:6]

since = timezone.now() - timedelta(days=7)
groups = defaultdict(list)
for s in ScheduledUpload.objects.filter(is_active=True).order_by('pk'):
    c = s.source_config or {}
    groups[(s.supplier_id, s.diamond_type)].append((s, code(c.get('api_endpoint') or (str(c.get('google_sheet_url')) + str(c.get('sheet_name'))) if s.upload_source != 'ftp' else c.get('ftp_file_path'))))
several = {k: v for k, v in groups.items() if len(v) > 1}
print(f"active: {sum(map(len, groups.values()))} | supplier + type: {len(groups)} | with several: {len(several)} ({sum(map(len, several.values()))} updates)")
same = sum(len(v) - len({(s.upload_source, c) for s, c in v}) for v in several.values())
print(f"exact copies of another update: {same}")
print("sources of the several:", Counter('+'.join(sorted({s.upload_source for s, _ in v})) for v in several.values()))
for (sid, kind), v in sorted(several.items(), key=lambda x: -len(x[1])):
    logs = BulkUploadLog.objects.filter(supplier_id=sid, diamond_type=kind, created_at__gte=since).exclude(status='SKIPPED')
    moved = [(l.created_at.strftime('%d %H:%M'), l.upload_source, l.status[:4], l.stock_added, l.stock_removed) for l in logs.order_by('created_at')]
    swing = [m for m in moved if m[3] and m[4]]
    model = NaturalDiamond if kind == 'ND' else LabGrownDiamond
    print(f"- {sid} {kind}: {len(v)} updates", [f"{s.upload_source[:3]}/{s.action[:3]}/{c}/{s.created_at:%d%b}" for s, c in v][:12],
          f"| stock {model.objects.filter(supplier_id=sid).count()} | runs {len(moved)} | added and removed in one run {len(swing)}", moved[-6:] if swing else '')
print("mails 'stock updated' caused by the several (successful runs, 7 days):",
      sum(BulkUploadLog.objects.filter(supplier_id=k[0], diamond_type=k[1], created_at__gte=since, status='SUCCESS').count() for k in several),
      "of", BulkUploadLog.objects.filter(created_at__gte=since, status='SUCCESS').count())
PYEOF
done
