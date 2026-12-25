#!/usr/bin/env bash
# READ-ONLY, both sites: can the database translate the names of time zones, and do searches "from this day" find anything?
# SELECT questions only; prints yes/no and counts. Changes nothing.
set -uo pipefail
for kind in -dev _production; do
  DIR=$(pm2 jlist | KIND=$kind python3 -c "
import json,os,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith(os.environ['KIND'])),''))")
  echo "== site $kind"
  cd "$DIR" || { echo "folder not found"; continue; }
  PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
  nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PYEOF'
from datetime import date
from django.contrib.auth.models import User
from django.db import connection
with connection.cursor() as cursor:
    cursor.execute("SELECT CONVERT_TZ('2026-01-01 00:00:00','UTC','Asia/Kolkata'), CONVERT_TZ('2026-01-01 00:00:00','+00:00','+05:30')")
    print('by name | by hours:', cursor.fetchone())
print('accounts:', User.objects.count(), '| found with a search from the year 2000 on:', User.objects.filter(date_joined__date__gte=date(2000, 1, 1)).count())
PYEOF
done
