#!/usr/bin/env bash
# Run ONE qa_tools test file on the DEVELOPMENT server only (never production).
#   dev_test.sh TEST_FILE      e.g. qa_tools/tests/d20261221_friendly_errors.py
# Runs ON the server through private_run.sh (output stays private).
set -uo pipefail
TEST="$1"
case "$TEST" in qa_tools/tests/*.py) ;; *) echo "STOP: only qa_tools/tests/*.py files"; exit 1;; esac
APP_DIR=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
[ -n "$APP_DIR" ] && [ -d "$APP_DIR/.git" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$APP_DIR"; [ -f "$TEST" ] || { echo "STOP: test file not in the development code"; exit 1; }
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
echo "development code: $(git rev-parse --short HEAD)"
out=$(nice -n 10 "$PY" manage.py shell < "$TEST" 2>&1)
echo "$out" | grep -E '^(FAIL|PASS)|pass=|RESULT|Traceback|Error' | tail -200
echo "$out" | grep -qE 'fail=0 tracebacks=0|RESULT ([0-9]+)/\1$' || { echo "STOP: the test did not pass"; exit 1; }
echo "DONE"
