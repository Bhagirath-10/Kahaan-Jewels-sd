import os
from django.db import connection, transaction
def run():
    if connection.settings_dict['NAME'] == os.environ.get('KJ_NOT_DB'):
        print('STOP: wrong database'); return
    from django.contrib.contenttypes.models import ContentType
    from django.db.models import Q
    from django.utils import timezone
    from apps.access import models as m
    from apps.mails_notifications.models import Notification
    kinds = ('STAFF_REPORT', 'STAFF_REPORT_MISSING', 'STAFF_REPORT_ANSWER', 'STAFF_REPORT_REMINDER', 'ALIGNED_STOCK_LIVE', 'ALIGNED_NO_STOCK',
             'ALIGNED_REGISTERED', 'ALIGNED_HANDED_OVER', 'ALIGNED_CONTACT_DUE')
    sets = {'reports': m.StaffDailyReport.objects.all(), 'tags': m.AlignedSupplier.objects.all(), 'talks': m.AlignmentNote.objects.all(),
            'stock made live': m.StockMadeLive.objects.all(), 'notices': Notification.objects.filter(notification_type__in=kinds)}
    others = {'leave': m.StaffLeave.objects.count(), 'leave notices': Notification.objects.filter(notification_type__startswith='STAFF_LEAVE').count(),
              'payouts': m.StaffPayout.objects.count(), 'payouts of a report': m.StaffPayout.objects.exclude(daily_report=None).count(),
              'targets': m.StaffProfile.objects.filter(supplier_target__gt=0).count(), 'staff': m.StaffProfile.objects.count()}
    when = lambda t: timezone.localtime(t).strftime('%d %b %H:%M')
    numbers = '-'.join(str(rows.count()) for rows in sets.values())
    if os.environ['KJ_MODE'] == 'look':
        for r in m.StaffDailyReport.objects.select_related('staff_user').order_by('created_at'):
            print(f"KJ report {r.report_date} of {r.staff_user.get_full_name() or r.staff_user.username} | sent {when(r.created_at)} | {r.status} | {r.hours_worked} h | file {'yes' if r.attachment else 'no'} | {' '.join(r.tasks_completed.split())[:70]}")
        for t in m.AlignedSupplier.objects.select_related('supplier').order_by('pk'):
            print(f"KJ tag {t.aligned_on} by {t.staff_name} | {(t.supplier.company_name if t.supplier_id else t.company_name + ' (not registered)')} | made {when(t.created_at)}")
        for l in m.StaffLeave.objects.select_related('staff_user').order_by('pk'):
            print(f"KJ leave of {l.staff_user.get_full_name() or l.staff_user.username} {l.first_day} to {l.last_day} | {l.status} | asked {when(l.created_at)}")
        print('KJ', ' | '.join(f'{k} {rows.count()}' for k, rows in sets.items())); print('KJ others (stay):', others); print('KJ numbers', numbers)
        return
    if numbers != os.environ.get('KJ_EXPECTED'):
        print('STOP: the numbers changed since the look:', numbers); return
    files = [r.attachment for r in m.StaffDailyReport.objects.exclude(attachment='').exclude(attachment=None)]
    with transaction.atomic():
        for name in ('stock made live', 'talks', 'tags', 'notices', 'reports'):
            print(f'KJ cleared {name}: {sets[name].delete()[1]}')
        left = [rows.model.objects.filter(pk__in=rows.values('pk')).count() for rows in sets.values()]
        same = {'leave': m.StaffLeave.objects.count(), 'payouts': m.StaffPayout.objects.count(), 'staff': m.StaffProfile.objects.count()}
        if any(left) or any(others[k] != n for k, n in same.items()):
            transaction.set_rollback(True); print('STOP: not as expected, nothing was changed', left, same); return
    print('KJ files of the reports kept on the disk:', len(files)); print('DONE')
run()
