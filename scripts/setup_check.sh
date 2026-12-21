#!/usr/bin/env bash
# Read-only server check (runs ON the server through private_run.sh).
# Usage: setup_check.sh APP_DIR BRANCH
echo "LOGIN OK"
d="$1"; b="$2"
if [ -d "$d" ]; then echo "APP_DIR exists"; else echo "APP_DIR NOT FOUND"; exit 0; fi
cd "$d"
if git rev-parse --git-dir >/dev/null 2>&1; then
  echo "git: on branch $(git rev-parse --abbrev-ref HEAD), commit $(git rev-parse --short HEAD)"
  if git ls-remote --exit-code --heads origin "$b" >/dev/null 2>&1; then echo "git: can reach the code repository, branch '$b' exists"; else echo "git: CANNOT fetch branch '$b' (wrong branch name or no access to the code repository)"; fi
  n=$(git status --porcelain -uno | wc -l); echo "git: $n edited tracked file(s) on the server"
  echo "git remote: $(git remote get-url origin | sed -E 's#^(https?://)[^@/]*@#\1#')"
  echo "git: status letters:"; git status --porcelain -uno | cut -c1-2 | sort | uniq -c | sed 's/^/  /'
  echo "git: files whose CONTENT differs (ignoring permission-only changes): $(git -c core.fileMode=false diff --name-only | wc -l)"
  echo "git: top folders with changes:"; git -c core.fileMode=false diff --name-only | cut -d/ -f1-2 | sort | uniq -c | sort -rn | head -12 | sed 's/^/  /'
  git fetch -q origin master dev 2>/dev/null
  for r in master dev; do
    git rev-parse -q --verify "origin/$r" >/dev/null || continue
    echo "git: files where the server differs from origin/$r: $(git -c core.fileMode=false diff --name-only "origin/$r" | wc -l)"
  done
  echo "git: newest file change on server: $(git -c core.fileMode=false diff --name-only | head -300 | xargs -r -d '\n' stat -c '%y' 2>/dev/null | sort | tail -1 | cut -c1-16)"
else echo "APP_DIR is not a git checkout"; fi
for t in pm2 curl flock mysqldump python3; do command -v $t >/dev/null && echo "tool ok: $t" || echo "tool MISSING: $t"; done
command -v pm2 >/dev/null && pm2 jlist 2>/dev/null | python3 -c "import json,sys;print('pm2 apps:', ', '.join(p['name']+'('+p['pm2_env']['status']+')' for p in json.load(sys.stdin)))" 2>/dev/null
command -v pm2 >/dev/null && pm2 jlist 2>/dev/null | python3 -c "
import json,sys
for p in json.load(sys.stdin):
    e=p['pm2_env']; print('pm2 app', p['name'], 'folder:', e.get('pm_cwd'), '| restarts:', e.get('restart_time'), '| started:', e.get('pm_uptime'))" 2>/dev/null
[ -r /var/log/nginx/access.log ] && echo "nginx access log readable" || echo "nginx access log NOT readable by this user"
