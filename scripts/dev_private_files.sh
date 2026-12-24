#!/usr/bin/env bash
# DEVELOPMENT only: runs the installed check that private files cannot be opened by a visitor. Harmless test files, removed again.
set -uo pipefail
APP_DIR="$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")"
[ -f "$APP_DIR/manage.py" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$APP_DIR"; PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
export KJ_PORT=$(grep -E "^\s*bind\s*=" gunicorn-cfg.py | head -1 | sed -E "s/.*:([0-9]+).*/\1/")
export KJ_SITE=$(grep -RlE "[:/]${KJ_PORT}([^0-9]|$)" /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null | xargs -r grep -hE '^\s*server_name' | sed -E 's/^\s*server_name//; s/;//' | tr ' ' '\n' | grep -v '^$' | sort -u | tr '\n' ' ')
echo "code $(git rev-parse --short HEAD) | site found: $([ -n "$KJ_SITE" ] && echo yes || echo no)"
git fetch -q origin "${1:-dev}" 2>/dev/null   # the newest version of the check; the installed code is not touched
git show FETCH_HEAD:qa_tools/check_private_files.py | nice -n 15 "$PY" manage.py shell 2>&1 | grep -E "^(PASS|FAIL|UNKNOWN|private|the site)|Error" | cut -c1-220
