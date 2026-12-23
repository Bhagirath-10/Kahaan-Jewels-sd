#!/usr/bin/env bash
# DEVELOPMENT only: real sign-up test for one contact, then remove what the test made.
#   dev_signup_test.sh key | look BLOB | run BLOB
# The contact arrives encrypted for this server (key made by "key"); it is never printed.
set -uo pipefail
MODE="$1"; BLOB="${2:-}"; K="$HOME/kj-ops/contact.key"; umask 077
if [ "$MODE" = key ]; then openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$K" 2>/dev/null; openssl pkey -in "$K" -pubout; echo DONE; exit 0; fi
case "$MODE" in look|run|clear) ;; *) echo "STOP: mode"; exit 1;; esac
DEV=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
[ -d "$DEV/.git" ] || { echo "STOP: development folder not found"; exit 1; }
KJ_CONTACT=$(printf %s "$BLOB" | base64 -d | openssl pkeyutl -decrypt -inkey "$K" -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 2>/dev/null) || { echo "STOP: could not read the contact"; exit 1; }
export KJ_CONTACT; cd "$DEV"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
KJ_MODE="$MODE" "$PY" manage.py shell < "$(dirname "$0")/dev_signup_test.py" 2>&1 | grep -E '^(KJ|STOP|DONE|[A-Za-z_.]+(Error|Exception))' | sed -E 's/[^ ]+@[^ ]+/…@…/g; s/[0-9]{10,}/…/g'
[ "$MODE" != look ] && rm -f "$K"; exit 0
