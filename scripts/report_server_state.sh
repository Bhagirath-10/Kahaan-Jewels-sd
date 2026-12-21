#!/usr/bin/env bash
# READ-ONLY: code state of the live app folder and of the development app folder (found from the
# PM2 app whose name ends in "-dev"). Changes nothing except refreshing git's remote refs (fetch).
# Usage: report_server_state.sh APP_DIR
set -uo pipefail
LIVE="${1:?APP_DIR}"
DEV=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys
for p in json.load(sys.stdin):
    if p['name'].endswith('-dev'): print(p['pm2_env'].get('pm_cwd','')); break" 2>/dev/null)
echo "## PM2 apps"
pm2 jlist 2>/dev/null | python3 -c "
import json,sys
for p in json.load(sys.stdin):
    e=p['pm2_env']; print('-', p['name'], '| cwd', e.get('pm_cwd'), '| script', e.get('pm_exec_path'), '| args', e.get('args'), '| interpreter', e.get('exec_interpreter'), '| status', e.get('status'), '| restarts', e.get('restart_time'))"
for d in "$LIVE" "$DEV"; do
  [ -n "$d" ] && [ -d "$d" ] || continue
  echo; echo "## Folder $d"
  cd "$d" || continue
  git fetch -q origin master dev 2>/dev/null
  echo "HEAD: $(git rev-parse --short HEAD) ($(git log -1 --format='%ad %s' --date=short | cut -c1-80)) branch: $(git rev-parse --abbrev-ref HEAD)"
  echo "edited tracked files (content): $(git -c core.fileMode=false diff --name-only | wc -l)"
  for r in master dev; do echo "differs from origin/$r: $(git -c core.fileMode=false diff --name-only origin/$r | wc -l) files"; done
  echo "edited files that differ from origin/master:"; git -c core.fileMode=false diff --name-only | while read -r f; do git -c core.fileMode=false diff --quiet origin/master -- "$f" 2>/dev/null || echo "  $f"; done | head -20
  echo "edited files that differ from origin/dev:"; git -c core.fileMode=false diff --name-only | while read -r f; do git -c core.fileMode=false diff --quiet origin/dev -- "$f" 2>/dev/null || echo "  $f"; done | head -20
  echo "gunicorn-local.py present: $([ -f gunicorn-local.py ] && echo yes || echo no)"
  echo "gunicorn-cfg.py settings:"; grep -E '^\s*(bind|workers|threads|timeout|graceful_timeout|worker_class)\s*=' gunicorn-cfg.py 2>/dev/null | sed 's/^/  /'
  PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
  echo "python: $PY"
  echo "unapplied migrations (on this folder's code):"
  nice -n 19 "$PY" manage.py showmigrations --plan 2>&1 | grep -F '[ ]' | head -20
done
