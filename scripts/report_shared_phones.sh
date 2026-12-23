#!/usr/bin/env bash
# READ-ONLY: supplier accounts that share a phone number (login mobile or company phone),
# compared on the last 10 digits. Database SELECTs only; changes nothing.
# Usage: report_shared_phones.sh APP_DIR
set -uo pipefail
cd "${1:?APP_DIR}" || exit 1
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
nice -n 19 "$PY" manage.py shell 2>/dev/null <<'PYEOF'
import re, collections
from apps.usermanagement.models import Supplier
d = lambda v: re.sub(r'\D', '', str(v or ''))[-10:]
rows = list(Supplier.objects.select_related('userprofile__user').order_by('id'))
groups = collections.defaultdict(list)
for s in rows:
    up = s.userprofile
    for field, val in (('login mobile', getattr(up, 'phonenumber', None)), ('company phone', s.phone_no)):
        k = d(val)
        if len(k) == 10:
            groups[k].append((s, field))
shared = {k: v for k, v in groups.items() if len({s.id for s, _ in v}) > 1}
print(f"suppliers: {len(rows)} | phone numbers used by more than one supplier: {len(shared)}")
for k, v in sorted(shared.items()):
    print(f"\n### number ending {k[-4:]} (full: {k})")
    seen = set()
    for s, field in v:
        u = s.userprofile.user
        print(f"- supplier #{s.id} | {s.company_name!r} | contact {s.contact_person_name!r} | matched on: {field}"
              f" | username {u.username} | email {u.email} | joined {s.created_at:%Y-%m-%d} | approved {s.is_approved}"
              f" | active {u.is_active} | groups {','.join(u.groups.values_list('name', flat=True))}"
              f" | ND/LGD stock {getattr(s, 'stock_count', '-')}")
PYEOF
