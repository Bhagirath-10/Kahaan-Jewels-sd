#!/usr/bin/env bash
# One-time safety snapshot of a server, WITHOUT changing the running site.
#   1. Backup of the code folder (without media/logs) to ~/kj-backups/
#   2. Non-locking database backup to ~/kj-backups/
#   3. The server's uncommitted code changes saved as a new branch in the code
#      repository (or, if the server cannot push, as a git bundle file).
# The checkout, its files, its index and HEAD are not touched (a temporary git
# index is used). Runs at lowest CPU/disk priority. Prints only counts/sizes.
#
# Usage: snapshot.sh APP_DIR BRANCH_NAME
set -Eeuo pipefail
APP_DIR="${1:?APP_DIR}"; SNAP="${2:?BRANCH_NAME}"
PYTHON="${PYTHON:-python3}"
BK="${HOME}/kj-backups"; mkdir -p "$BK"; chmod 700 "$BK"
STAMP=$(date -u +%Y%m%d-%H%M%S)
say() { echo "$(date -u +%H:%M:%S) $*"; }

cd "$APP_DIR"
[ -f .venv/bin/activate ] && . .venv/bin/activate
[ -f venv/bin/activate ] && . venv/bin/activate

# Free space check: code folder size (without media) + database size, x1.5 margin.
CODE_KB=$(du -sk --exclude=./media --exclude=./logs --exclude='*/__pycache__' --exclude=./node_modules . | cut -f1)
DB_INFO=$("$PYTHON" manage.py shell -c "
from django.db import connection as c
with c.cursor() as k:
    k.execute('SELECT COALESCE(SUM(data_length+index_length),0) FROM information_schema.tables WHERE table_schema=DATABASE()')
    print(int(k.fetchone()[0]//1024))" 2>/dev/null | tail -n 1)
DB_KB=${DB_INFO:-0}
FREE_KB=$(df -k "$HOME" | awk 'NR==2{print $4}')
NEED_KB=$(( (CODE_KB + DB_KB) * 3 / 2 ))
say "code folder (without media): $((CODE_KB/1024)) MB · database: $((DB_KB/1024)) MB · free disk: $((FREE_KB/1024)) MB"
[ "$FREE_KB" -gt "$NEED_KB" ] || { say "STOPPED: not enough free disk for the backups (need about $((NEED_KB/1024)) MB). Nothing was changed."; exit 1; }

# 1. Code folder backup.
say "1/3 code folder backup..."
nice -n 19 ionice -c3 tar -czf "$BK/code-$STAMP.tar.gz" --exclude=./media --exclude=./logs \
  --exclude='*/__pycache__' --exclude=./node_modules -C "$APP_DIR" .
chmod 600 "$BK/code-$STAMP.tar.gz"
say "    saved ($(du -h "$BK/code-$STAMP.tar.gz" | cut -f1))"

# 2. Database backup (non-locking).
say "2/3 database backup..."
"$PYTHON" manage.py shell -c "
from django.conf import settings as s; d=s.DATABASES['default']
print(d['HOST'] or '127.0.0.1'); print(d.get('PORT') or 3306); print(d['USER']); print(d['PASSWORD']); print(d['NAME'])" 2>/dev/null \
| { read -r H; read -r P; read -r U; read -r PW; read -r N;
    MYSQL_PWD="$PW" nice -n 19 ionice -c3 mysqldump --single-transaction --quick --routines --no-tablespaces -h "$H" -P "$P" -u "$U" "$N"; } \
| nice -n 19 gzip > "$BK/db-$STAMP-snapshot.sql.gz"
chmod 600 "$BK/db-$STAMP-snapshot.sql.gz"
say "    saved ($(du -h "$BK/db-$STAMP-snapshot.sql.gz" | cut -f1))"

# 3. Save uncommitted code changes as a branch (temporary index; checkout untouched).
say "3/3 saving the server's code changes to branch '$SNAP'..."
TMPIDX=$(mktemp); trap 'rm -f "$TMPIDX"' EXIT
export GIT_INDEX_FILE="$TMPIDX"
git read-tree HEAD
EXCL=(':!.env' ':!*.env' ':!.env.*' ':!media' ':!logs' ':!*.sql' ':!*.sql.gz' ':!*.pem' ':!*.key' ':!*.p12' ':!db.sqlite3' ':!*.log')
nice -n 19 git add -u -- . "${EXCL[@]}"
# New (untracked) code files in the code folders.
UNTR=$(git ls-files --others --exclude-standard -- apps config templates static "${EXCL[@]}" \
       | grep -E '\.(py|html|js|css|json|txt|md|xml|svg)$' | grep -v '__pycache__' || true)
NUNTR=$(printf '%s' "$UNTR" | grep -c . || true)
[ -n "$UNTR" ] && printf '%s\n' "$UNTR" | nice -n 19 git add --pathspec-from-file=-
TREE=$(git write-tree)
unset GIT_INDEX_FILE
NCHG=$(git diff --name-only HEAD "$TREE" | wc -l)
COMMIT=$(git -c user.name="Bhagirath-10" -c user.email="merbhagirath25@gmail.com" commit-tree "$TREE" -p HEAD \
         -m "Live server snapshot $STAMP: code changes that existed only on the server" -m "Saved before switching the server to git-based deploys. $NCHG files ($NUNTR new).")
say "    snapshot has $NCHG changed files ($NUNTR new code files), excluding .env, media, logs and keys"
if git push -q origin "$COMMIT:refs/heads/$SNAP" 2>/dev/null; then
  say "    pushed to branch '$SNAP' in the code repository"
else
  git bundle create "$BK/snapshot-$STAMP.bundle" "$COMMIT" ^HEAD >/dev/null 2>&1 || git bundle create "$BK/snapshot-$STAMP.bundle" "$COMMIT" >/dev/null 2>&1
  chmod 600 "$BK/snapshot-$STAMP.bundle"
  say "    the server may not push to the code repository; saved as a bundle file in ~/kj-backups instead"
fi
say "done — the running site, its files and its git checkout were not changed"
