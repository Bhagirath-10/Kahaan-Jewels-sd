#!/usr/bin/env bash
# Run qa_tools test files on the DEVELOPMENT server only (never production).
#   dev_test.sh TEST_FILE | ALL
# Isolation for the test run only: e-mails go to memory (none are sent), background jobs run
# in-process and the cache is in memory (Redis is not used, so nothing reaches the shared queue
# or cache that the live site also uses).
set -uo pipefail
TEST="$1"
case "$TEST" in ALL|qa_tools/tests/*.py) ;; *) echo "STOP: only qa_tools/tests/*.py files or ALL"; exit 1;; esac
APP_DIR=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
[ -n "$APP_DIR" ] && [ -d "$APP_DIR/.git" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$APP_DIR"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
export EMAIL_BACKEND=django.core.mail.backends.locmem.EmailBackend REDIS_HOST=127.0.0.255 \
       CELERY_BROKER_URL=memory:// CELERY_RESULT_BACKEND=cache+memory:// DJANGO_EXTRA_ALLOWED_HOSTS=testserver PYTHONWARNINGS=ignore
"$PY" manage.py shell -c "
from django.conf import settings as s
assert 'locmem' in s.EMAIL_BACKEND and 'redis' not in str(s.CACHES).lower(), 'isolation not active'
print('isolation: e-mail', s.EMAIL_BACKEND.split('.')[-1], '| cache', s.CACHES['default']['BACKEND'].split('.')[-1], '| database', s.DATABASES['default']['NAME'])
assert 'prod' not in s.DATABASES['default']['NAME'], 'refusing: production database'" 2>&1 | tail -2 | tee /tmp/kj-iso.txt
grep -q "^isolation:" /tmp/kj-iso.txt || { echo "STOP: could not isolate the test run"; exit 1; }
echo "development code: $(git rev-parse --short HEAD)"
if [ "$TEST" = ALL ]; then FILES=$(ls qa_tools/tests/*.py); else [ -f "$TEST" ] || { echo "STOP: test file not in the development code"; exit 1; }; FILES="$TEST"; fi
bad=0; n=0
for f in $FILES; do
  n=$((n+1))
  out=$(timeout 900 nice -n 10 "$PY" manage.py shell < "$f" 2>&1)
  p=$(echo "$out" | grep -c '^PASS'); fl=$(echo "$out" | grep -c '^FAIL'); tb=$(echo "$out" | grep -c 'Traceback')
  res=$(echo "$out" | grep -E 'RESULT [0-9]+/[0-9]+' | tail -1)
  ok=yes; { [ "$fl" -gt 0 ] || [ "$tb" -gt 0 ]; } && ok=no
  [ -n "$res" ] && echo "$res" | grep -qE 'RESULT ([0-9]+)/\1$' || { [ -n "$res" ] && ok=no; }
  [ "$p" = 0 ] && [ -z "$res" ] && ok=no
  echo "$(basename "$f"): pass=$p fail=$fl tracebacks=$tb ${res} $([ $ok = yes ] && echo OK || echo FAILED)"
  if [ $ok = no ]; then bad=$((bad+1)); echo "$out" | grep -E '^FAIL' | head -8 | cut -c1-300 | sed 's/^/    /'; echo "$out" | grep -A40 -m2 'Traceback' | grep -E '^  File|^[A-Za-z_.]+(Error|Exception|DoesNotExist)' | grep -vE '/usr/lib/|site-packages' | tail -12 | cut -c1-300 | sed -E "s/'[^']{20,}'/'…'/g; s/^/    /"; fi
done
echo "files: $n failed: $bad"
[ "$bad" = 0 ] || { echo "STOP: $bad test file(s) did not pass"; exit 1; }
echo "DONE"
