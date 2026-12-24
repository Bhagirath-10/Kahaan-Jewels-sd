#!/usr/bin/env bash
# DEVELOPMENT only: starts the timed job of the customer module once, exactly as the first page of the day would.
# Output: numbers only.
set -uo pipefail
APP_DIR="$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")"
[ -f "$APP_DIR/manage.py" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$APP_DIR"; PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
echo "code $(git rev-parse --short HEAD)"
look() { "$PY" manage.py shell 2>/dev/null <<'PY'
from django.conf import settings
from django.db.models import Count
from apps.crm import models as crm
from apps.crm.services import first_steps
from apps.mails_notifications.models import Notification
assert 'prod' not in settings.DATABASES['default']['NAME'], 'refusing: production database'
state = crm.CrmJobState.objects.filter(pk=1).first()
print('customers', crm.CrmCustomer.objects.count(), 'inquiries', dict(crm.CrmInquiry.objects.values_list('status').annotate(n=Count('pk'))),
      'older', crm.CrmInquiry.objects.filter(is_imported=True).count(), 'orders', crm.CrmOrder.objects.count(),
      'notices', Notification.objects.filter(notification_type__startswith='CRM_').count())
print('last run', state and state.last_run_at, 'by the scheduler', state and state.scheduler_run_at, 'failed', (state and state.failed_steps) or 'nothing')
print('first steps', [(step.key, step.done) for step in first_steps.open_steps()])
PY
}
"$PY" manage.py shell -c "from django.conf import settings; assert 'prod' not in settings.DATABASES['default']['NAME']" 2>/dev/null || { echo "STOP: not the development database"; exit 1; }
echo "== before"; look
t=$(date +%s); timeout 300 nice -n 10 "$PY" manage.py run_crm_job 2>&1 | tail -3 | cut -c1-300; echo "seconds $(( $(date +%s) - t ))"
echo "== after"; look
