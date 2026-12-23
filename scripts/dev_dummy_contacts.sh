#!/usr/bin/env bash
# DEVELOPMENT database only: replace old e-mail addresses and mobile numbers with dummy ones.
#   dev_dummy_contacts.sh check|apply
# check = full rehearsal inside a transaction that is rolled back. apply = backup first, then commit.
# Kept as they are: accounts created today (IST) or later, and the admin/staff team accounts.
# Prints counts only, never an address or number.
set -uo pipefail
MODE="${1:?check or apply}"; case "$MODE" in check|apply) ;; *) echo "STOP: check or apply"; exit 1;; esac
dir_of() { pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('$1')),''))"; }
DEV=$(dir_of -dev); LIVE=$(dir_of _production)
[ -d "$DEV" ] && [ -d "$LIVE" ] && [ "$(realpath "$DEV")" != "$(realpath "$LIVE")" ] || { echo "STOP: folders"; exit 1; }
dbinfo() { ( cd "$1" && PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
  "$PY" manage.py shell -c "
from django.conf import settings as s; d=s.DATABASES['default']
print('KJDB'); print(d['HOST'] or '127.0.0.1'); print(d.get('PORT') or 3306); print(d['USER']); print(d['PASSWORD']); print(d['NAME'])" 2>/dev/null | sed -n '/^KJDB$/,$p' | tail -n +2 ); }
mapfile -t D < <(dbinfo "$DEV"); mapfile -t L < <(dbinfo "$LIVE")
[ -n "${D[4]:-}" ] && [ -n "${L[4]:-}" ] || { echo "STOP: could not read the database names"; exit 1; }
[ "${D[4]}" != "${L[4]}" ] || { echo "STOP: development uses the live database"; exit 1; }
case "${D[4],,}" in *prod*|*live*) echo "STOP: the database name looks like production"; exit 1;; esac
cd "$DEV"; PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
if [ "$MODE" = apply ]; then
  BK="$HOME/kj-backups"; mkdir -p "$BK"; chmod 700 "$BK"; F="$BK/devdb-before-dummy-contacts-$(date -u +%Y%m%d-%H%M%S).sql.gz"
  ( umask 077; MYSQL_PWD="${D[3]}" nice -n 19 mysqldump --single-transaction --quick --routines -h "${D[0]}" -P "${D[1]}" -u "${D[2]}" "${D[4]}" 2>/dev/null | nice -n 19 gzip > "$F" )
  gzip -t "$F" && zcat "$F" | tail -n 3 | grep -q "Dump completed" || { rm -f "$F"; echo "STOP: backup failed; nothing changed"; exit 1; }
  echo "development database backup saved ($(du -h "$F" | cut -f1))"
fi
KJ_MODE="$MODE" KJ_NOT_DB="${L[4]}" nice -n 19 "$PY" manage.py shell < "$(dirname "$0")/dev_dummy_contacts.py" 2>&1 | grep -E '^(KJ|STOP|DONE|[A-Za-z_.]+(Error|Exception))' | tee /tmp/kj-dummy.out
grep -q '^DONE' /tmp/kj-dummy.out || { rm -f /tmp/kj-dummy.out; echo "STOP: not completed; nothing was committed"; exit 1; }
rm -f /tmp/kj-dummy.out
