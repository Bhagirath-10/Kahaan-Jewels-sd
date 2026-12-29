def kj_account():
    import os
    from django.conf import settings
    from django.contrib.auth.models import User
    from django.db.models import Q
    if 'prod' in settings.DATABASES['default']['NAME'].lower() or 'DevEmailBackend' not in settings.EMAIL_BACKEND:
        print('STOP: not the development setup'); return
    words, _, secret = os.environ['KJ_WANTED'].partition('|')
    pick, _, words = words.partition(':')      # "123:some words" = account 123, or ":some words"
    names = Q()
    for w in words.split():
        names &= (Q(first_name__icontains=w) | Q(last_name__icontains=w) | Q(username__icontains=w)
                  | Q(userprofile__supplier__company_name__icontains=w))
    found = User.objects.filter(names, userprofile__supplier__isnull=False).distinct().order_by('id')
    rows = list(found[:40]); print(f'KJ suppliers with this name: {len(rows)}')
    for u in rows:
        s = u.userprofile.supplier
        own = u.email if u.email.endswith('@example.com') else '(another address)'
        print(f"KJ   account {u.id} | company {s.company_name!r} | name {u.get_full_name()!r} | roles {sorted(u.groups.values_list('name', flat=True))} | staff {u.is_staff} | super {u.is_superuser}"
              f" | active {u.is_active} | joined {u.date_joined:%d %b %Y} | last sign-in {u.last_login and u.last_login.strftime('%d %b %Y')} | address {own} | signs in with address {u.username == u.email}")
    if os.environ['KJ_MODE'] != 'password': print('DONE look only'); return
    chosen = [u for u in rows if str(u.id) == pick]
    if len(chosen) != 1: print('STOP: name exactly one account from the list'); return
    u = chosen[0]
    from apps.kahaanadmin.account_guard import is_privileged
    if u.is_staff or u.is_superuser or is_privileged(u): print('STOP: this is a team account'); return
    from django.contrib.auth.password_validation import validate_password
    from django.core.exceptions import ValidationError
    from apps.access.utils import logout_user_everywhere
    try: validate_password(secret, user=u)
    except ValidationError as e: print('STOP: refused by the password rules:', ' '.join(e.messages)); return
    others = User.objects.exclude(pk=u.pk).values_list('pk', 'password'); before = hash(tuple(others.order_by('pk')))
    u.set_password(secret); u.save(update_fields=['password']); logout_user_everywhere(u)
    u.refresh_from_db()
    from django.contrib.auth import authenticate
    print('KJ saved:', u.check_password(secret), '| other accounts unchanged:', before == hash(tuple(others.order_by('pk'))))
    who = authenticate(None, username=u.username, password=secret)
    print('KJ sign-in with the address and this password works:', bool(who and who.pk == u.pk))
    print('DONE password set')
kj_account()
