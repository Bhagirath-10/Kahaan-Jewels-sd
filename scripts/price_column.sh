#!/usr/bin/env bash
# The price column of automatic updates that read the price BEFORE discount as the price per carat.
#   price_column.sh APP_DIR look            read-only: which updates, and how many rows would be right
#   price_column.sh APP_DIR apply COUNT     changes exactly COUNT updates, only after a database backup;
#                                           each update runs once and goes back to its old column if that
#                                           does not bring more stones
set -euo pipefail
APP_DIR="$1"; MODE="${2:-look}"; COUNT="${3:-0}"
case "$MODE" in look|apply) ;; *) echo "unknown mode"; exit 1;; esac
cd "$APP_DIR"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
echo "## Price column: $MODE (folder runs $(git rev-parse --short=8 HEAD))"

if [ "$MODE" = apply ]; then
  BK="$HOME/kj-backups"; mkdir -p "$BK"; chmod 700 "$BK"; FILE="$BK/db-$(date -u +%Y%m%d-%H%M%S)-before-price-column.sql.gz"
  "$PY" manage.py shell -c "
from django.conf import settings as s; d=s.DATABASES['default']
print(d['HOST'] or '127.0.0.1'); print(d.get('PORT') or 3306); print(d['USER']); print(d['PASSWORD']); print(d['NAME'])" 2>/dev/null \
  | { read -r H; read -r P; read -r U; read -r PW; read -r N;
      MYSQL_PWD="$PW" nice -n 19 mysqldump --single-transaction --quick --routines -h "$H" -P "$P" -u "$U" "$N"; } \
  | nice -n 19 gzip > "$FILE" || { echo "database backup failed; nothing changed"; exit 1; }
  gunzip -c "$FILE" | tail -1 | grep -q "Dump completed" || { echo "database backup is not complete; nothing changed"; exit 1; }
  chmod 600 "$FILE"; echo "database backup saved ($(du -h "$FILE" | cut -f1))"
fi

KJ_MODE="$MODE" KJ_COUNT="$COUNT" "$PY" manage.py shell 2>&1 <<'PYEOF' | grep -E "^KJ|Error|Traceback" || true
import os
from django.utils import timezone
def run():
    from apps.bulkupload.models import BulkUploadLog, BulkUploadStaging, ScheduledUpload
    from apps.bulkupload.scheduler.executor import execute_scheduled_upload
    from apps.bulkupload.stock_safety import supplier_can_auto_approve
    from apps.naturaldiamond.models import NaturalDiamond
    from apps.labgrowndiamond.models import LabGrownDiamond
    models = {'ND': NaturalDiamond, 'LGD': LabGrownDiamond}
    PRICE, WRONG, RIGHT = 'price_per_carat_usd_supplier', 'RATE', 'NET_RATE'
    def number(v):
        try: return float(str(v).replace(',', '').replace('$', ''))
        except ValueError: return None
    def stones(u):
        rows = models[u.diamond_type].objects.filter(supplier_id=u.supplier_id)
        return rows.count(), rows.filter(availability='YES', is_approved=True).count(), rows.filter(is_approved=False).count()
    chosen = []
    for u in ScheduledUpload.objects.filter(is_active=True, upload_source='api').select_related('supplier'):
        columns = u.field_mapping or {}
        if columns.get(PRICE) != WRONG or columns.get('price_usd_supplier') != 'NET_VALUE': continue
        log = BulkUploadLog.objects.filter(supplier_id=u.supplier_id, diamond_type=u.diamond_type, is_current=True).order_by('-pk').first()
        rows = list(BulkUploadStaging.objects.filter(upload_log=log).values_list('raw_data', flat=True)) if log else []
        fits = known = 0
        for raw in rows:
            n = [number((raw or {}).get(k)) for k in (RIGHT.replace('_', ' '), 'WEIGHT', 'TOTAL PRICE')]
            if None in n: continue
            known += 1; fits += abs(n[0] * n[1] - n[2]) <= max(0.01 * n[2], 0.05)
        good = known >= 100 and fits >= 0.8 * known
        print(f'KJ {u.supplier.company_name} | {u.diamond_type} | refused rows {len(rows)}, with {RIGHT} right {fits} of {known} | saved, on sale, waiting for approval {stones(u)} | new stones go on sale at once: {supplier_can_auto_approve(u.supplier)} | next run {u.next_run_at} | {"CHOSEN" if good else "left alone"}')
        if good: chosen.append(u)
    print(f'KJ chosen {len(chosen)}')
    if os.environ['KJ_MODE'] == 'look':
        # updates that already read the net price: are the saved prices right, and what is not on sale
        from collections import Counter
        for u in ScheduledUpload.objects.filter(is_active=True, upload_source='api').select_related('supplier'):
            if (u.field_mapping or {}).get(PRICE) != RIGHT: continue
            rows = list(models[u.diamond_type].objects.filter(supplier_id=u.supplier_id).values('availability', 'carat', PRICE, 'price_usd_supplier', 'price_usd', 'updated_at'))
            full = [r for r in rows if r['carat'] and r[PRICE] and r['price_usd_supplier']]
            right = sum(abs(float(r[PRICE]) * float(r['carat']) - float(r['price_usd_supplier'])) <= max(0.01 * float(r['price_usd_supplier']), 0.05) for r in full)
            below = sum(float(r['price_usd'] or 0) < float(r['price_usd_supplier']) for r in full)
            print(f"KJ {u.supplier.company_name} | {u.diamond_type} | {Counter(r['availability'] for r in rows)} | price per carat x weight is the total for {right} of {len(rows)} | buyer price missing or below the supplier price {below} | next run {u.next_run_at}")
            for log in BulkUploadLog.objects.filter(supplier_id=u.supplier_id, diamond_type=u.diamond_type).order_by('-pk')[:2]:
                print(f'KJ    run {log.created_at:%d %b %H:%M} {log.status} new {log.stock_added} removed {log.stock_removed} problems {len(log.errors or [])}', Counter(str(e.get('column') or e.get('field')) if isinstance(e, dict) else str(e)[:40] for e in (log.errors or [])).most_common(4))
    if os.environ['KJ_MODE'] != 'apply': return
    if len(chosen) != int(os.environ['KJ_COUNT']):
        print('KJ another number of updates than expected; nothing changed'); return
    for u in chosen:
        before, old = stones(u), dict(u.field_mapping)
        u.field_mapping = {**old, PRICE: RIGHT}
        u.save(update_fields=['field_mapping'])
        answer = execute_scheduled_upload(u, run_async=False)
        if answer.get('success'):
            ScheduledUpload.objects.filter(pk=u.pk).update(last_run_at=timezone.now())
        after = stones(u)
        log = BulkUploadLog.objects.filter(supplier_id=u.supplier_id, diamond_type=u.diamond_type).order_by('-pk').first()
        print(f'KJ {u.supplier.company_name}: saved, on sale, waiting for approval {before} -> {after} | {log.status} new {log.stock_added} removed {log.stock_removed} still refused {len(log.errors or [])} | {str(answer)[:160]}')
        if after[0] <= before[0]:
            u.field_mapping = old; u.save(update_fields=['field_mapping'])
            print('KJ    not better: old column put back')
run()
PYEOF
