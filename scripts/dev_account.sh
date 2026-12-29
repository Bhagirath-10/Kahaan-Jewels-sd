#!/usr/bin/env bash
# DEVELOPMENT only: find a supplier's test account, or give it the password the owner chose.
#   dev_account.sh look|password BLOB     (BLOB is encrypted for this server and never printed)
set -uo pipefail
MODE="$1"; BLOB="${2:-}"; K="$HOME/kj-ops/contact.key"; umask 077
case "$MODE" in look|password) ;; *) echo "STOP: mode"; exit 1;; esac
DEV=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
[ -d "$DEV/.git" ] || { echo "STOP: development folder not found"; exit 1; }
KJ_WANTED=$(printf %s "$BLOB" | base64 -d | openssl pkeyutl -decrypt -inkey "$K" -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 2>/dev/null) || { echo "STOP: could not read the request"; exit 1; }
export KJ_WANTED; cd "$DEV"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
KJ_MODE="$MODE" "$PY" manage.py shell < "$(dirname "$0")/dev_account.py" 2>&1 | grep -E '^(KJ|STOP|DONE|[A-Za-z_.]+(Error|Exception))'
[ "$MODE" = password ] && rm -f "$K"; exit 0
