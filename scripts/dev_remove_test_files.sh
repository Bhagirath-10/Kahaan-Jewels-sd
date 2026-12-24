#!/usr/bin/env bash
# DEVELOPMENT only: removes the files that earlier check runs left behind. $1 = fingerprint of the agreed list of names.
# The list is made again; it must be exactly the agreed one and no record may point to a file, otherwise nothing is removed.
set -uo pipefail
APP_DIR="${KJ_APP_DIR:-$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")}"
[ -f "$APP_DIR/manage.py" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$APP_DIR"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
KJ_LIST="${1:?}" nice -n 15 "$PY" manage.py shell 2>/dev/null <<'PY'
import hashlib, os
from datetime import datetime, timezone
from django.apps import apps
from django.conf import settings
from django.db.models import FileField
assert 'prod' not in settings.DATABASES['default']['NAME'], 'refusing: production database'
root, found = str(settings.MEDIA_ROOT), []
first, last = datetime(2026, 12, 24, 15, 5, tzinfo=timezone.utc).timestamp(), datetime(2026, 12, 24, 21, 25, tzinfo=timezone.utc).timestamp()
for folder, _, names in os.walk(root):
    found += [os.path.relpath(os.path.join(folder, name), root) for name in names if first < os.path.getmtime(os.path.join(folder, name)) < last]
used = [name for model in apps.get_models() for field in model._meta.concrete_fields if isinstance(field, FileField)
        for name in model.objects.filter(**{f'{field.name}__in': found}).values_list(field.name, flat=True)]
same = hashlib.sha256(''.join(f'{name}\n' for name in sorted(found)).encode()).hexdigest() == os.environ['KJ_LIST']
print('found', len(found), 'used by a record', len(used), 'the agreed list:', same)
if same and not used:
    for name in found: os.remove(os.path.join(root, name))
    print('removed', len(found), 'left', sum(os.path.exists(os.path.join(root, name)) for name in found))
else: print('STOP: nothing removed')
PY
