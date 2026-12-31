#!/usr/bin/env bash
# READ-ONLY: which stock uploads are marked as running, and how the uploads of the last hours ended.
# Reads the database (SELECT only). Changes nothing. Usage: report_running_uploads.sh APP_DIR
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
from collections import Counter
from datetime import timedelta
from django.utils import timezone
from apps.bulkupload.models import BulkUploadLog
now = timezone.now(); logs = BulkUploadLog.objects.select_related('supplier')
print('now', now.strftime('%d %b %H:%M:%S UTC'))
print('## marked as running, any age:', logs.filter(status='IN_PROGRESS').count())
for l in logs.filter(status='IN_PROGRESS').order_by('-created_at')[:25]:
    print('  #%s | %s | %s | %s | schedule %s | %s | added %s removed %s' % (l.pk, l.created_at.strftime('%d %b %H:%M:%S'), l.supplier.company_name, l.diamond_type, l.schedule_id, l.upload_source, l.stock_added, l.stock_removed))
print('## started in the last 3 hours, by quarter of an hour (UTC)')
c = Counter((l.created_at.strftime('%H:') + '%02d' % (l.created_at.minute // 15 * 15), l.status) for l in logs.filter(created_at__gte=now - timedelta(hours=3)))
for k, n in sorted(c.items()): print('  ', *k, n)
PYEOF
echo "RUNNING UPLOADS DONE"
