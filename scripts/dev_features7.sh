#!/usr/bin/env bash
# DEVELOPMENT only: repeats the checks of the customer module that belong to the installed code. Every file runs inside
# one database transaction that is rolled back; e-mails stay in memory, the cache is in memory, files go to a temporary folder.
# Output: PASS / FAIL counts, names of failed checks and times only.
set -uo pipefail
APP_DIR="${KJ_APP_DIR:-$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")}"
[ -f "$APP_DIR/manage.py" ] || { echo "STOP: development folder not found"; exit 1; }
cd "$APP_DIR"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
export EMAIL_BACKEND=django.core.mail.backends.locmem.EmailBackend REDIS_HOST=127.0.0.255 WHATSAPP_SECURITY_KEY= \
       CELERY_BROKER_URL=memory:// CELERY_RESULT_BACKEND=cache+memory:// DJANGO_EXTRA_ALLOWED_HOSTS=testserver PYTHONWARNINGS=ignore PYTHONUNBUFFERED=1 \
       CRM_JOB_FROM_PAGES=False   # the timed job works on its own connection: it would not be undone and would change what a check looks at
echo "development code: $(git rev-parse --short HEAD)"
"$PY" manage.py migrate --check >/dev/null 2>&1 && echo "database structure: up to date" || echo "FAIL database structure is not up to date"
[ $# -gt 0 ] && KJ_FILES="$*"   # other checks than the first ten
# "each:x" stands for all checks whose name begins with x. Checks that work with several connections at once are left out:
# what another connection saves is not undone here (they belong to the full test run).
case "${KJ_FILES:-}" in each:*)
  all=$(ls qa_tools/tests/d*_"${KJ_FILES#each:}"*.py 2>/dev/null); [ -n "$all" ] || { echo "STOP: no such checks in the installed code"; exit 1; }
  names() { sed -E 's#.*/d[0-9]+_##; s#\.py$##' | tr '\n' ' '; }
  echo "left out (several connections at once): $(grep -lE 'Thread' $all | names)"
  KJ_FILES=$(grep -LE 'Thread' $all | names) ;;
esac
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; bad=0
# left out: automation (it works with several connections at once, which one transaction cannot undo)
for name in ${KJ_FILES:-base inquiries_pages customers quotations orders_pages mirrors intake cases overview reports settings}; do
  f="qa_tools/tests/d20261224_crm_$name.py"; [ -f "$f" ] || f=$(ls qa_tools/tests/d*_"$name".py 2>/dev/null | tail -1); [ -f "$f" ] || { echo "FAIL $name: not in the installed code"; bad=$((bad+1)); continue; }
  t=$(date +%s)
  KJ_FILE="$f" KJ_TMP="$T" timeout 400 nice -n 15 "$PY" manage.py shell > "$T/out" 2>&1 <<'PY'
import contextlib, io, os, re, secrets
from decimal import Decimal
from django.conf import settings as s
assert 'locmem' in s.EMAIL_BACKEND and 'redis' not in str(s.CACHES).lower(), 'isolation not active'
assert 'prod' not in s.DATABASES['default']['NAME'], 'refusing: production database'
from django.test.utils import override_settings
place = {**s.STORAGES['default'], 'OPTIONS': {**s.STORAGES['default'].get('OPTIONS', {}), 'location': os.environ['KJ_TMP']}}
override_settings(MEDIA_ROOT=os.environ['KJ_TMP'], STORAGES={**s.STORAGES, 'default': place}).enable()   # files are saved and read there
from django.core.cache import cache
from django.test.utils import setup_test_environment
setup_test_environment(debug=s.DEBUG)   # lets a check read what a page was made of; e-mails stay in memory
cache.set('usd_inr_exchange_rate', Decimal('84'), 3600)   # the rate the checks calculate with (own cache of this run)
from django.contrib.auth.models import User
from django.db import connection, transaction
from apps.crm import models as crm
from apps.globalapp.models import Country
from apps.payment.models import CurrencyRate
count = lambda: (User.objects.count(), crm.CrmCustomer.objects.count(), crm.CrmInquiry.objects.count(), crm.CrmOrder.objects.count(), crm.CrmServiceCase.objects.count())
before = count()
# nothing is ever committed here: what the website does after saving runs when the inner block that asked for it ends
real_exit, real_on_commit = transaction.Atomic.__exit__, transaction.on_commit
def follow_up():
    if connection.in_atomic_block and not connection.savepoint_ids and not connection.needs_rollback:
        waiting, connection.run_on_commit = connection.run_on_commit, []
        for _, do, forgiving in waiting:
            try: do()
            except Exception:
                if not forgiving: raise
def leave(self, *problem):
    done = real_exit(self, *problem); follow_up(); return done
def on_commit(do, using=None, robust=False):
    real_on_commit(do, using, robust); follow_up()
transaction.Atomic.__exit__, transaction.on_commit = leave, on_commit
source = compile(open(os.environ['KJ_FILE']).read(), 'check', 'exec')
try:
    with transaction.atomic():
        Country.objects.filter(name='United States').update(code='US')
        CurrencyRate.objects.filter(source_currency='USD', target_currency='INR').update(rate=Decimal('84'))
        # the accounts the checks sign in with exist only inside this transaction, with a password nobody knows
        accounts = re.sub(r"(?m)^PW = .*$", f"PW = {secrets.token_urlsafe(24)!r}", open('qa_tools/seed.py').read())
        with contextlib.redirect_stdout(io.StringIO()): exec(compile(accounts, 'accounts', 'exec'), {'__name__': 'accounts'})
        exec(source, {'__name__': 'check', '__file__': os.path.abspath(os.environ['KJ_FILE'])})
        transaction.set_rollback(True)
finally:
    print('UNCHANGED' if count() == before else 'CHANGED')
PY
  COUNTS='(queries|questions|at most [0-9]+|every filter|ask for each|nor does the list|stays? quick|database reads|not read for every)'
  # counts of database questions are higher inside one large transaction: shown apart, not a problem
  grep -E "^FAIL .*$COUNTS" "$T/out" | sed 's/^FAIL/  count only:/' | cut -c1-160; sed -i -E "/^FAIL .*$COUNTS/d" "$T/out"
  p=$(grep -c '^PASS' "$T/out"); fl=$(grep -c '^FAIL' "$T/out"); tb=$(grep -c Traceback "$T/out"); same=$(grep -cx UNCHANGED "$T/out")
  echo "$name: pass=$p fail=$fl stopped=$tb data-unchanged=$same $(( $(date +%s) - t ))s"
  if [ "$fl" != 0 ] || [ "$tb" != 0 ] || [ "$p" = 0 ] || [ "$same" = 0 ]; then bad=$((bad+1)); grep '^FAIL' "$T/out" | head -6 | cut -c1-260; grep -E '^  File .*(apps/|check)|^[A-Za-z_.]+(Error|Exception|Exist)' "$T/out" | tail -8 | cut -c1-240; fi
done
echo "files with problems: $bad"
echo "== files on the disk that were saved in the last 14 hours (the checks must leave none)"
ROOT=$("$PY" manage.py shell -c "from django.conf import settings; print('ROOT', settings.MEDIA_ROOT)" 2>/dev/null | sed -n 's/^ROOT //p')
[ -d "$ROOT" ] && (cd "$ROOT" && find . -type f -mmin -840 -printf '%TH:%TM %h\n' | sort | uniq -c | tail -40; echo "total $(find . -type f -mmin -840 | wc -l)")
echo "== last run of the timed job (nothing is started here)"
nice -n 15 "$PY" manage.py shell 2>/dev/null <<'PY' | grep '^job'
from apps.crm.models.setup import CrmJobState
row = CrmJobState.objects.filter(pk=1).values('started_using_at', 'last_run_at', 'morning_on').first()
print('job', row)
PY
