#!/usr/bin/env bash
# READ-ONLY: working copies left in the supplier FTP folders, and automatic updates whose own file is gone.
# Counts, sizes, dates and supplier ids only; no names. Changes nothing.
set -uo pipefail
for kind in -dev _production; do
  DIR=$(pm2 jlist | KIND=$kind python3 -c "
import json,os,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith(os.environ['KIND'])),''))")
  echo "== site $kind"
  cd "$DIR" || { echo "folder not found"; continue; }
  PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
  nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PYEOF'
import glob, os
from collections import Counter
from datetime import datetime, timedelta
from django.utils import timezone
from apps.bulkupload.models import BulkUploadLog, ScheduledUpload

folders, state, detail = {}, Counter(), []
for s in ScheduledUpload.objects.filter(is_active=True, upload_source='ftp').order_by('supplier_id', 'pk'):
    c = s.source_config or {}
    folder = os.path.join(c.get('ftp_directory') or '', 'uploads')
    if folder not in folders:
        files = [f for pat in ('*.xlsx', '*.csv', '*.xls') for f in glob.glob(os.path.join(folder, pat))]
        folders[folder] = (os.path.isdir(folder), [f for f in files if '_mapped' in os.path.basename(f)], files, s.supplier_id)
    exists, mapped, files, _ = folders[folder]
    own = os.path.exists(os.path.join(folder, c.get('ftp_file_path') or '?'))
    newest = max(files, key=os.path.getmtime) if files else None
    if own:
        state['own file there'] += 1
    elif not newest:
        state['no folder' if not exists else 'no file at all'] += 1
    elif '_mapped' in os.path.basename(newest):
        state['OWN FILE GONE, would read a WORKING COPY'] += 1
        runs = BulkUploadLog.objects.filter(supplier_id=s.supplier_id, diamond_type=s.diamond_type, upload_source='ftp',
                                            created_at__gte=timezone.now() - timedelta(days=7)).exclude(status='SKIPPED')
        detail.append((s.supplier_id, s.diamond_type, 'schedule', s.pk, 'name marks', os.path.basename(newest).count('_mapped'),
                       'working copies', len(mapped), 'runs 7 days', dict(Counter(runs.values_list('status', flat=True)))))
    else:
        state['own file gone, reads the newest stock file'] += 1
print(dict(state))
print('folders', len(folders), '| with working copies', sum(1 for f in folders.values() if f[1]),
      '| working copies', sum(len(f[1]) for f in folders.values()),
      '| MB', round(sum(os.path.getsize(p) for f in folders.values() for p in f[1]) / 1e6, 1))
recent = [os.path.getmtime(p) for f in folders.values() for p in f[1]]
if recent:
    print('oldest', datetime.fromtimestamp(min(recent)).date(), 'newest', datetime.fromtimestamp(max(recent)).date())
for d in detail[:40]:
    print('-', *d)
# folders without any real stock file: after the correction these updates ask for a new upload
bare = [f for f in folders.values() if f[1] and len(f[1]) == len(f[2])]
week = timezone.now() - timedelta(days=7)
print('folders with working copies only', len(bare))
for f in bare[:40]:
    logs = BulkUploadLog.objects.filter(supplier_id=f[3], upload_source='ftp', created_at__gte=week)
    print('-', f[3], 'copies', len(f[1]), 'newest', datetime.fromtimestamp(max(map(os.path.getmtime, f[1]))).date(),
          'longest name', max(len(os.path.basename(x)) for x in f[1]), 'runs 7 days', dict(Counter(logs.values_list('status', flat=True))))
PYEOF
done
