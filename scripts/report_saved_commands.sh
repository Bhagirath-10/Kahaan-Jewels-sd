#!/usr/bin/env bash
# Read-only: would the saved automatic updates still be sent the same way with a new version of the login code?
#   report_saved_commands.sh APP_DIR BRANCH
# The new code is read from git into memory; nothing on the server is changed and no outside address is asked.
set -euo pipefail
cd "$1"
case "$2" in hotfix/*) ;; *) echo "only hotfix/... branches"; exit 1;; esac
git fetch -q origin "$2"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
export KJ_REF; KJ_REF=$(git rev-parse FETCH_HEAD)
echo "## Saved updates checked with ${KJ_REF:0:8} (the folder runs $(git rev-parse --short=8 HEAD))"
"$PY" manage.py shell 2>&1 <<'PYEOF' | grep -E "^KJ|Error" || true
import os, subprocess, types, sys, collections
def new(path, name, change=lambda s: s):
    text = subprocess.run(['git', 'show', f"{os.environ['KJ_REF']}:{path}"], capture_output=True, text=True, check=True).stdout
    module = types.ModuleType(name); sys.modules[name] = module; exec(compile(change(text), name, 'exec'), module.__dict__); return module
def run():
    from apps.bulkupload.models import ScheduledUpload
    from apps.bulkupload.api import curl_utils as old
    curl = new('apps/bulkupload/api/curl_utils.py', 'kj_curl_new')
    login = new('apps/bulkupload/api/supplier_login.py', 'kj_login_new', lambda s: s.replace('from apps.bulkupload.api.curl_utils import', 'from kj_curl_new import'))
    count = collections.Counter()
    for u in ScheduledUpload.objects.filter(upload_source='api').order_by('pk').iterator():
        source = (u.source_config or {}).get('api_endpoint') or ''
        state = f"active={u.is_active} last run {u.last_run_at:%d %b %H:%M}" if u.last_run_at else f"active={u.is_active} never run"
        kind = 'command' if old.is_curl_command(source) else 'link'
        count[kind] += 1
        if kind == 'link':
            continue
        before, after = old.parse_curl_command(source), curl.parse_curl_command(login.repaired(source))
        notes = []
        if login.repaired(source) != source: notes.append('repaired')
        if before != after: notes.append('sent differently: ' + ','.join(k for k in (after or {}) if (before or {}).get(k) != after.get(k)))
        if login.empty_login(source): notes.append('STOPPED: empty login')
        if notes: count['changed'] += 1; print('KJ', f'update {u.pk} {state}:', '; '.join(notes))
    print('KJ total', dict(count))
run()
PYEOF
