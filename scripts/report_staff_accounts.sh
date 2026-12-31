#!/usr/bin/env bash
# Read-only: how many staff accounts exist, and who of them can write the daily report (Super Admins do not write one)?
#   report_staff_accounts.sh APP_DIR
# Only counts and first names are read; nothing is changed.
set -euo pipefail
cd "$1"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
echo "## Staff accounts and daily reports (folder runs $(git rev-parse --short=8 HEAD))"
REDIS_PORT=1 "$PY" manage.py shell 2>&1 <<'PYEOF' | grep -E "^KJ|Error" || true
from datetime import timedelta
from django.db.models import Q
from django.utils import timezone
def run():
    from django.contrib.auth.models import User
    from apps.access.models import StaffDailyReport, StaffProfile
    from apps.access.roles import is_super_admin
    day = timezone.localdate()
    people = list(User.objects.filter(is_active=True).filter(Q(is_staff=True) | Q(is_superuser=True) | Q(groups__name__in=('subadmin', 'superadmin', 'Management', 'Admin', 'Operations'))).distinct())
    profiles = set(StaffProfile.objects.filter(is_active=True).values_list('user_id', flat=True))
    admins = [u for u in people if is_super_admin(u)]
    staff = [u for u in people if not is_super_admin(u)]
    print(f'KJ office accounts {len(people)}: Super Admins {len(admins)} (with a staff profile {sum(u.pk in profiles for u in admins)}), staff who can write a report {len(staff)} (with a staff profile {sum(u.pk in profiles for u in staff)})')
    for word, group in (('Super Admin', admins), ('staff', staff)):
        for u in group:
            last = u.last_login and (day - timezone.localdate(u.last_login)).days
            print(f"KJ   {word}: {u.first_name or 'no first name'} | staff profile {'yes' if u.pk in profiles else 'no'} | last sign-in {'never' if last is None else str(last) + ' days ago'}")
    sent = StaffDailyReport.objects.all()
    print(f"KJ daily reports so far {sent.count()}, in the last 30 days {sent.filter(report_date__gte=day - timedelta(days=30)).count()}")
run()
PYEOF
