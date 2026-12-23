#!/usr/bin/env bash
# Kahaan Jewels — daily server health and log summary.
#
# Runs ON the server (sent over SSH by .github/workflows/logs.yml).
# Output is kept private (see private_run.sh): saved on the server and in the
# private code repository, never printed in the public run logs.
#
# Usage: log_report.sh LABEL APP_DIR NGINX_ACCESS_LOG PM2_APPS [HOURS]
set -uo pipefail

LABEL="${1:?LABEL}"; APP_DIR="${2:?APP_DIR}"; ACCESS_LOG="${3:-/var/log/nginx/access.log}"; PM2_APPS="${4:-}"; HOURS="${5:-24}"
REPORT_DIR="${HOME}/kj-reports"; mkdir -p "$REPORT_DIR"; chmod 700 "$REPORT_DIR"
FULL="$REPORT_DIR/report-$(date -u +%Y%m%d-%H%M).txt"
SINCE_EPOCH=$(( $(date +%s) - HOURS * 3600 ))

# Turn a request path into a safe pattern: no query string, numbers and long ids replaced.
normalise='{ p=$0; sub(/\?.*/,"",p); gsub(/\/[0-9]+/,"/:n",p); gsub(/\/[A-Za-z0-9_-]{20,}/,"/:id",p); gsub(/[^A-Za-z0-9_\/:.-]/,"",p); print p }'

echo "## ${LABEL} server — last ${HOURS}h (generated $(date -u '+%d %b %Y %H:%M UTC'))"
echo

# 0. The web server keeps one log per site. Use the log of the site that belongs to this application
#    (the site block that mentions its folder); the configured file is only the fallback.
SITE_LOG=$( (nginx -T 2>/dev/null || cat /etc/nginx/nginx.conf /etc/nginx/sites-enabled/* /etc/nginx/conf.d/* 2>/dev/null) | python3 -c '
import os, re, sys
app = sys.argv[1].rstrip("/") + "/"
text = re.sub(r"(?m)^\s*#.*$", "", sys.stdin.read())
logs = []
for start in re.finditer(r"\bserver\s*\{", text):
    depth, i = 1, start.end()
    while i < len(text) and depth:
        depth += {"{": 1, "}": -1}.get(text[i], 0); i += 1
    block = text[start.end():i]
    if app in block:
        logs += re.findall(r"\baccess_log\s+([^\s;]+)", block)
logs = [x for x in dict.fromkeys(logs) if x != "off" and os.access(x, os.R_OK)]
if logs:
    print(max(logs, key=os.path.getsize))
' "$APP_DIR" 2>/dev/null)
if [ -n "$SITE_LOG" ]; then ACCESS_LOG="$SITE_LOG"; else SITE_LOG="none found, using the general web log"; fi

# 1. Web traffic from the nginx access log (combined format; request_time as last field if configured).
if [ -r "$ACCESS_LOG" ]; then
  RECENT=$(mktemp)
  if command -v gawk >/dev/null; then
  { [ -r "$ACCESS_LOG.1" ] && cat "$ACCESS_LOG.1"; cat "$ACCESS_LOG"; } | gawk -v since="$SINCE_EPOCH" '
    BEGIN{split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec",m," "); for(i=1;i<=12;i++) mon[m[i]]=i}
    { if (match($0,/\[[0-9]+\/[A-Za-z]+\/[0-9]+:[0-9]+:[0-9]+:[0-9]+/)) {
        t=substr($0,RSTART+1,RLENGTH-1); split(t,a,/[\/:]/)
        e=mktime(a[3]" "mon[a[2]]" "a[1]" "a[4]" "a[5]" "a[6]); if (e>=since) print } }' > "$RECENT"
  else
    cat "$ACCESS_LOG" > "$RECENT"   # no gawk: use today's log file as-is
  fi
  TOTAL=$(wc -l < "$RECENT")
  S5=$(awk '$9 ~ /^5/' "$RECENT" | wc -l); S4=$(awk '$9 ~ /^4/' "$RECENT" | wc -l)
  echo "### Traffic"
  echo "- Log file: $(basename "$ACCESS_LOG") (site log: $( [ "$SITE_LOG" = "$ACCESS_LOG" ] && echo yes || echo "$SITE_LOG"))"
  echo "- Requests: $TOTAL · server errors (5xx): $S5 · not found / refused (4xx): $S4"
  if [ "$TOTAL" -gt 0 ]; then
    awk -v t="$TOTAL" -v s="$S5" 'BEGIN{printf "- Server error rate: %.2f%%\n", (s*100)/t}'
  fi
  echo
  echo "### Pages with server errors (5xx)"
  awk '$9 ~ /^5/ {print $7}' "$RECENT" | awk "$normalise" | sort | uniq -c | sort -rn | head -10 | awk '{printf "- %s × %s\n",$1,$2}'
  [ "$S5" -eq 0 ] && echo "- none"
  echo
  echo "### Most common 404 pages (possible broken links)"
  awk '$9 == 404 {print $7}' "$RECENT" | awk "$normalise" | grep -vE '\.(php|env|git|asp)|wp-' | sort | uniq -c | sort -rn | head -10 | awk '{printf "- %s × %s\n",$1,$2}'
  echo
  if awk 'NR==1{exit !($NF ~ /^[0-9]+\.[0-9]+$/)}' "$RECENT"; then
    echo "### Slowest pages (average seconds, min 5 requests)"
    awk '{print $7, $NF}' "$RECENT" | awk '{ p=$1; sub(/\?.*/,"",p); gsub(/\/[0-9]+/,"/:n",p); gsub(/\/[A-Za-z0-9_-]{20,}/,"/:id",p); gsub(/[^A-Za-z0-9_\/:.-]/,"",p); print p, $2 }' \
      | awk '{s[$1]+=$2; c[$1]++} END{for(k in s) if(c[k]>=5) printf "%.2f %d %s\n", s[k]/c[k], c[k], k}' | sort -rn | head -10 \
      | awk '{printf "- %ss avg over %s requests: %s\n",$1,$2,$3}'
    echo
  fi
  cp "$RECENT" "$FULL.access"; chmod 600 "$FULL.access"; rm -f "$RECENT"
else
  echo "### Traffic"; echo "- access log not readable at the configured path"; echo
fi

# 2. Application errors (Django errors.log + PM2 error logs): error TYPES only.
echo "### Application error types (Django and background jobs)"
ERRS=$(mktemp)
[ -r "$APP_DIR/logs/errors.log" ] && find "$APP_DIR/logs" -name 'errors.log*' -newermt "@$SINCE_EPOCH" -exec cat {} + >> "$ERRS" 2>/dev/null
IFS=',' read -ra APPS <<< "$PM2_APPS"
for a in "${APPS[@]}"; do
  f=$(pm2 jlist 2>/dev/null | python3 -c "import json,sys;print(next((p['pm2_env'].get('pm_err_log_path','') for p in json.load(sys.stdin) if p['name']=='$a'),''))" 2>/dev/null)
  [ -n "$f" ] && [ -r "$f" ] && tail -n 20000 "$f" >> "$ERRS"
done
grep -oE '^[A-Za-z_.]*(Error|Exception|Timeout|Denied|DoesNotExist|Invalid[A-Za-z]*)\b' "$ERRS" | sort | uniq -c | sort -rn | head -10 | awk '{printf "- %s × %s\n",$1,$2}'
grep -qE '(Error|Exception)\b' "$ERRS" || echo "- none"
cp "$ERRS" "$FULL.errors"; chmod 600 "$FULL.errors"; rm -f "$ERRS"
echo

# 3. Processes and machine.
echo "### Processes"
for a in "${APPS[@]}"; do
  pm2 jlist 2>/dev/null | python3 -c "
import json,sys
for p in json.load(sys.stdin):
    if p['name']=='$a':
        e=p['pm2_env']; print(f\"- {p['name']}: {e.get('status')} · restarts {e.get('restart_time',0)} · memory {round(p['monit']['memory']/1048576)} MB\")" 2>/dev/null
done
echo
echo "### Server"
df -h "$APP_DIR" | awk 'NR==2{printf "- Disk used: %s of %s (%s)\n",$3,$2,$5}'
free -m | awk '/^Mem:/{printf "- Memory used: %d of %d MB\n",$3,$2}'
awk '{printf "- Load (1/5/15 min): %s %s %s\n",$1,$2,$3}' /proc/loadavg
[ -r "$HOME/kj-deploy.log" ] && echo "- Last deploy: $(grep -E 'deploy OK|FAILED|rollback' "$HOME/kj-deploy.log" | tail -n 1 | cut -c1-80)"
ls -1t "$REPORT_DIR"/report-* 2>/dev/null | tail -n +43 | xargs -r rm -f
