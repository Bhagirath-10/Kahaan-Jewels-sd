def kj_account():
    import os
    from django.conf import settings
    from django.contrib.auth.models import User
    from django.db.models import Q
    if 'prod' in settings.DATABASES['default']['NAME'].lower() or 'DevEmailBackend' not in settings.EMAIL_BACKEND:
        print('STOP: not the development setup'); return
    words, secret, address = (os.environ['KJ_WANTED'].split('|') + ['', ''])[:3]; address = address.strip().lower()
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
    if address:
        from django.apps import apps
        from django.core.validators import validate_email
        from django.db import connection, transaction
        try: validate_email(address)
        except ValidationError: print('STOP: not a valid address'); return
        if User.objects.filter(Q(username__iexact=address) | Q(email__iexact=address)).exclude(pk=u.pk).exists():
            print('STOP: another account uses this address'); return
        old, q, n = u.email, connection.ops.quote_name, 0
        if not old.endswith('@example.com'): print('STOP: the present address is not a dummy'); return
        # the dummy stood in for this one person: every record that holds exactly it gets the address back
        with transaction.atomic(), connection.cursor() as c:
            for m in apps.get_models():
                o = m._meta
                if not o.managed or o.proxy or 'log' in o.db_table: continue
                for f in o.concrete_fields:
                    if f.name.lower().endswith('email') and f.get_internal_type() in ('CharField', 'EmailField'):
                        c.execute(f"UPDATE {q(o.db_table)} SET {q(f.column)}=%s WHERE {q(f.column)}=%s", [address, old])
                        if c.rowcount: print(f'KJ   {o.db_table}.{f.column}: {c.rowcount}'); n += c.rowcount
            c.execute("UPDATE auth_user SET username=%s WHERE id=%s AND username=%s", [address, u.pk, old])
        u.refresh_from_db()
        s = u.userprofile.supplier
        if old in (s.alternate_emails or []):
            s.alternate_emails = [address if a == old else a for a in s.alternate_emails]; s.save(update_fields=['alternate_emails'])
        print('KJ address given back:', u.email.lower() == address and u.username.lower() == address, '| records:', n)
    others = User.objects.exclude(pk=u.pk).values_list('pk', 'password'); before = hash(tuple(others.order_by('pk')))
    u.set_password(secret); u.save(update_fields=['password']); logout_user_everywhere(u)
    u.refresh_from_db()
    from django.contrib.auth import authenticate
    print('KJ saved:', u.check_password(secret), '| other accounts unchanged:', before == hash(tuple(others.order_by('pk'))))
    who = authenticate(None, username=address or u.username, password=secret)
    print('KJ sign-in with the address and this password works:', bool(who and who.pk == u.pk))
    print('DONE password set')
kj_account()
