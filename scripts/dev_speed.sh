#!/usr/bin/env bash
# DEVELOPMENT only: how long pages take there. Runs a check from the private code repository inside one undone transaction.
set -uo pipefail
APP_DIR="$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")"
[ -f "$APP_DIR/manage.py" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$APP_DIR"; PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
export EMAIL_BACKEND=django.core.mail.backends.locmem.EmailBackend REDIS_HOST=127.0.0.255 WHATSAPP_SECURITY_KEY= CRM_JOB_FROM_PAGES=False \
       CELERY_BROKER_URL=memory:// CELERY_RESULT_BACKEND=cache+memory:// PYTHONWARNINGS=ignore
echo "code $(git rev-parse --short HEAD) | $(uptime | sed 's/.*load/load/') | processors $(nproc)"
git fetch -q origin "${1:-dev}" 2>/dev/null   # only the check is new; the installed code is not touched
git show "FETCH_HEAD:qa_tools/${2:-crm_speed.py}" | timeout 600 "$PY" manage.py shell 2>&1 | grep -E "^SPEED|Error" | cut -c1-420
