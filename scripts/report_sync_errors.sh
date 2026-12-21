#!/usr/bin/env bash
# READ-ONLY investigation: why suppliers receive "Inventory Sync Attention Required" e-mails.
# Reads the database (SELECT only) and the scheduler's PM2 logs. Changes nothing.
# Runs ON the server through private_run.sh, so the output stays private.
# Usage: report_sync_errors.sh APP_DIR [DAYS]
set -uo pipefail
APP_DIR="${1:?APP_DIR}"; DAYS="${2:-7}"
cd "$APP_DIR" || exit 1
PY=""
for c in "$APP_DIR/venv/bin/python" "$APP_DIR/.venv/bin/python" "$APP_DIR/env/bin/python"; do [ -x "$c" ] && PY="$c" && break; done
if [ -z "$PY" ]; then
  PY=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys,os
for p in json.load(sys.stdin):
    i=p['pm2_env'].get('exec_interpreter','')
    if os.path.sep in i and 'python' in i and p['pm2_env'].get('pm_cwd','').rstrip('/')==os.environ['D'].rstrip('/'): print(i); break" D="$APP_DIR" 2>/dev/null)
fi
PY="${PY:-python3}"
echo "python: $PY"
echo
echo "## Database (read-only)"
nice -n 19 "$PY" manage.py shell <<PYEOF 2>&1 | grep -v "^[0-9]* objects imported"
from collections import Counter, defaultdict
from datetime import timedelta
from urllib.parse import urlsplit
from django.utils import timezone
from apps.bulkupload.models import BulkUploadLog, ScheduledUpload

since = timezone.now() - timedelta(days=${DAYS})
def where(url):
    # Only host + path: query strings, headers and curl options can hold supplier keys.
    import re
    text = str(url or '')
    m = re.search(r'https?://[^\s"\'<>]+', text)
    if m:
        u = urlsplit(m.group(0)); return (u.hostname or '') + (u.path or '')
    if text.lower().startswith('curl'):
        return '(curl command)'
    return re.sub(r'(?i)(key|token|secret|pass\w*)[=:]\s*\S+', r'\1=…', text)[:60]
def msg(errs):
    try:
        m = errs[0]['issues'][0]['message']
    except Exception:
        m = str(errs)
    import re
    m = re.sub(r'\?[^\s)\'"]*', '?…', str(m))
    return re.sub(r'(?i)(key|token|secret|authorization|pass\w*)(["\']?\s*[=:]\s*)\S+', r'\1\2…', m)[:160]

errs = BulkUploadLog.objects.filter(status='ERROR', created_at__gte=since).select_related('supplier')
print(f"Failed upload runs in the last ${DAYS} days: {errs.count()}")
by_day = Counter(e.created_at.astimezone().strftime('%Y-%m-%d') for e in errs)
for d in sorted(by_day): print(f"  {d}: {by_day[d]}")
print()
print("By supplier / feed / message (each failed run = 1 e-mail to supplier + 1 to admin):")
groups = Counter()
for e in errs:
    groups[(getattr(e.supplier, 'company_name', '?'), e.diamond_type, e.upload_source, where(e.file_name), msg(e.errors))] += 1
for (s, t, src, f, m), n in groups.most_common(60):
    print(f"- {n:4d} x | {s} | {t} | {src} | {f}\n         {m}")
print()
print("Messages overall:")
for m, n in Counter(msg(e.errors) for e in errs).most_common(15):
    print(f"- {n:4d} x {m}")
print()
print("Active schedules:")
by_feed = defaultdict(list)
for s in ScheduledUpload.objects.filter(is_active=True).select_related('supplier'):
    cfg = s.source_config or {}
    feed = where(cfg.get('api_endpoint') or cfg.get('google_sheet_url') or cfg.get('ftp_file_path') or '')
    by_feed[(s.supplier_id, s.upload_source, feed)].append(s.diamond_type)
    last_ok = BulkUploadLog.objects.filter(supplier=s.supplier, diamond_type=s.diamond_type, upload_source=s.upload_source).exclude(status='ERROR').order_by('-created_at').values_list('created_at', 'status').first()
    print(f"- #{s.id} {getattr(s.supplier,'company_name','?')} | {s.diamond_type} | {s.upload_source} | {s.frequency} | action={s.action} | feed={feed} | last run={s.last_run_at} | last non-error log={last_ok}")
shared = [(k, v) for k, v in by_feed.items() if len(set(v)) > 1]
print()
print(f"Feeds used by BOTH a natural and a lab-grown schedule: {len(shared)}")
for (sid, src, feed), types in shared: print(f"- supplier {sid} | {src} | {feed} | {sorted(set(types))}")
print()
print("API schedules created/changed in the period, with that supplier's API upload logs (times in server local time):")
recent = ScheduledUpload.objects.filter(upload_source='api').filter(updated_at__gte=since).select_related('supplier') | ScheduledUpload.objects.filter(upload_source='api', created_at__gte=since).select_related('supplier')
for s in recent.distinct().order_by('created_at'):
    cfg = s.source_config or {}
    print(f"- #{s.id} {getattr(s.supplier,'company_name','?')} | {s.diamond_type} | active={s.is_active} | {s.frequency} | created={s.created_at.astimezone():%m-%d %H:%M:%S} | updated={s.updated_at.astimezone():%m-%d %H:%M:%S} | last run={s.last_run_at.astimezone().strftime('%m-%d %H:%M:%S') if s.last_run_at else None} | feed={where(cfg.get('api_endpoint'))}")
    for l in BulkUploadLog.objects.filter(supplier=s.supplier, upload_source='api', created_at__gte=since).order_by('created_at')[:20]:
        print(f"    log {l.created_at.astimezone():%m-%d %H:%M:%S} | {l.diamond_type} | {l.status} | rows={getattr(l,'total_rows',None)} | {msg(l.errors) if l.errors else ''}")
PYEOF
echo
echo "## Scheduler log (last failures)"
for a in $(pm2 jlist 2>/dev/null | python3 -c "import json,sys;print(' '.join(p['name'] for p in json.load(sys.stdin) if 'sched' in p['name'] or 'celery' in p['name']))" 2>/dev/null); do
  for k in pm_out_log_path pm_err_log_path; do
    f=$(pm2 jlist 2>/dev/null | python3 -c "import json,sys;print(next((p['pm2_env'].get('$k','') for p in json.load(sys.stdin) if p['name']=='$a'),''))" 2>/dev/null)
    [ -r "$f" ] || continue
    echo "### $a ($k)"
    echo "failed lines: $(grep -c 'Scheduled upload .* failed' "$f" 2>/dev/null)"
    grep -E 'Scheduled upload .* (failed|SKIPPED|executed successfully)|not notifying again|Failed to send error emails|Scheduled feed: kept' "$f" 2>/dev/null | tail -n 40 | sed -E 's/\?[^ )]*/?…/g; s/(key|token|secret|authorization|pass[a-z]*)([^[:alnum:] ]?[[:space:]]*[=:][[:space:]]*)[^ ]+/\1\2…/Ig' | cut -c1-300
  done
done
echo
echo "## Run-now / API setup requests today (nginx access log, path + status only)"
for f in /var/log/nginx/access.log; do
  [ -r "$f" ] || continue
  { grep -E '"POST [^"]*(run-now|/api/|field-mapping|fetch|extract)[^"]*"' "$f" 2>/dev/null | grep -i "sched\|api" | tail -n 40 \
   | awk '{print $4, $6, $7, $9}' | sed -E 's/\?[^ ]*/?…/g' | cut -c1-200; } || true
done
echo
echo "## Supplier API refusals (HTTP 429 and other non-200) in the web app logs"
for a in $(pm2 jlist 2>/dev/null | python3 -c "import json,sys;print(' '.join(p['name'] for p in json.load(sys.stdin) if 'production' in p['name']))" 2>/dev/null); do
  for k in pm_out_log_path pm_err_log_path; do
    f=$(pm2 jlist 2>/dev/null | python3 -c "import json,sys;print(next((p['pm2_env'].get('$k','') for p in json.load(sys.stdin) if p['name']=='$a'),''))" 2>/dev/null)
    [ -r "$f" ] || continue
    echo "### $a ($k)"
    { grep -B1 -E 'API Error - URL:' "$f" 2>/dev/null | tail -n 30 \
      | sed -E 's/\?[^ ,]*/?…/g; s/(key|token|secret|authorization|pass[a-z]*)([^[:alnum:] ]?[[:space:]]*[=:][[:space:]]*)[^ ,]+/\1\2…/Ig' | cut -c1-400; } || true
  done
done
