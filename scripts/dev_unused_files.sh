#!/usr/bin/env bash
# DEVELOPMENT only, reads only: uploaded or generated files of the last hours ($1, default 24) that no record points to.
set -uo pipefail
APP_DIR="${KJ_APP_DIR:-$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")}"
[ -f "$APP_DIR/manage.py" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$APP_DIR"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
KJ_HOURS="${1:-24}" nice -n 15 "$PY" manage.py shell 2>/dev/null <<'PY'
import os, time
from datetime import datetime
from django.apps import apps
from django.conf import settings
from django.db.models import FileField
root, since, found = str(settings.MEDIA_ROOT), time.time() - 3600 * float(os.environ['KJ_HOURS']), {}
for folder, _, names in os.walk(root):
    for name in names:
        path = os.path.join(folder, name); when = os.path.getmtime(path)
        if when > since: found[os.path.relpath(path, root)] = when, os.path.getsize(path)
used = {}
for model in apps.get_models():
    for field in model._meta.concrete_fields:
        if isinstance(field, FileField):
            try:
                for name in model.objects.filter(**{f'{field.name}__in': list(found)}).values_list(field.name, flat=True): used[name] = model._meta.label
            except Exception as problem: print('not read', model._meta.label, field.name, type(problem).__name__)
print('files', len(found), 'used by a record', len(used))
for name, (when, size) in sorted(found.items(), key=lambda one: one[1]):
    print(datetime.fromtimestamp(when).strftime('%d %b %H:%M:%S'), size, used.get(name, 'NO RECORD'), name)
PY
