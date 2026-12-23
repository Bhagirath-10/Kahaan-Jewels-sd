#!/usr/bin/env bash
# DEVELOPMENT only: copies public blog pictures that are missing in the development folder from the
# live folder (live is only read; nothing is overwritten), then opens the late-loading home sections.
set -uo pipefail
dir_of() { pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('$1')),''))"; }
DEV=$(dir_of -dev); LIVE=$(dir_of _production)
[ -d "$DEV" ] && [ -d "$LIVE/media/blogs" ] && [ "$DEV" != "$LIVE" ] || { echo "folders not clear; nothing done"; exit 1; }
umask 022; cd "$LIVE/media/blogs" || exit 1; n=0
while read -r f; do
  [ -e "$DEV/media/blogs/$f" ] && continue
  mkdir -p "$DEV/media/blogs/$(dirname "$f")" && nice -n 19 cp "$f" "$DEV/media/blogs/$f" && n=$((n+1))
done < <(find . -type f \( -name '*.webp' -o -name '*.jpg' -o -name '*.jpeg' -o -name '*.png' \) -size -8M | sed 's#^\./##')
chmod -R go+rX "$DEV/media/blogs"; echo "blog pictures copied to development: $n"
PORT=$(grep -E "^\s*bind\s*=" "$DEV/gunicorn-cfg.py" | head -1 | sed -E "s/.*:([0-9]+).*/\1/")
for u in $(grep -oE "/fetch-[a-z-]+/" -h "$DEV/apps/frontend/templates/home.html" | sort -u) /fetch-showcase-section/ /fetch-deal-of-the-day-section/; do
  curl -s -o /tmp/kj-part.$$ -m 30 -H 'X-Requested-With: XMLHttpRequest' -H "Referer: http://127.0.0.1:$PORT/" -w "$u %{http_code} %{size_download} bytes\n" "http://127.0.0.1:$PORT$u"
done; rm -f /tmp/kj-part.$$
