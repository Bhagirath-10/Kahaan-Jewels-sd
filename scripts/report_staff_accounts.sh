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
    try:   # the version with the end-of-day report
        from apps.access.daily_reports import people as p
        from apps.access.models import AccessSettings
        at = AccessSettings.get_solo()
        print(f"KJ settings: reminder {'on' if at.staff_report_reminder else 'off'} at {at.staff_report_reminder_at}, reports expected from {at.staff_reports_since}")
        for d in (day, day + timedelta(days=1)):
            print(f"KJ expected on {d}: {', '.join(p.name_of(u) for u in p.without_report(d)) or 'nobody'}")
        print('KJ can open the page:', ', '.join(p.name_of(u) for u in staff if p.writes_reports(u)))
        from django_apscheduler.models import DjangoJob, DjangoJobExecution
        job = DjangoJob.objects.filter(pk='system_daily_report_reminders').first()
        print('KJ reminder job:', f'registered, next run {timezone.localtime(job.next_run_time):%d %b %H:%M} IST' if job and job.next_run_time else 'NOT registered')
        for run_ in DjangoJobExecution.objects.filter(job_id='system_daily_report_reminders').order_by('-id')[:4]:
            print(f'KJ   run {timezone.localtime(run_.run_time):%d %b %H:%M} {run_.status} {str(run_.exception or "")[:120]}')
        from apps.mails_notifications.models import Notification
        for n in Notification.objects.filter(notification_type__startswith='STAFF_REPORT', created_at__gte=timezone.now() - timedelta(hours=20)).select_related('user').order_by('id')[:30]:
            print(f"KJ notice {timezone.localtime(n.created_at):%d %b %H:%M} {n.notification_type} to {n.user.first_name if n.user else 'the admins'} | read {getattr(n, 'is_read', '?')}")
        for r in sent.filter(report_date__gte=day - timedelta(days=1)).select_related('staff_user'):
            print(f"KJ report of {r.report_date} by {r.staff_user.first_name} sent {timezone.localtime(r.created_at):%d %b %H:%M}")
    except ImportError as e: print('KJ (older version without the end-of-day report)', e)
run()
PYEOF
for l in $(pm2 jlist 2>/dev/null | python3 -c "
import json,sys
for q in json.load(sys.stdin):
    if 'scheduler' in q['name']:
        print(q['pm2_env'].get('pm_out_log_path','')); print(q['pm2_env'].get('pm_err_log_path',''))"); do
  [ -f "$l" ] && tail -n 4000 "$l" | grep -iE "daily report|daily_report" | tail -5 | cut -c1-200; done || true
