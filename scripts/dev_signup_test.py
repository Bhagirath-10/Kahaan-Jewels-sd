def kj():
    import os, re, json, secrets, time, threading
    from unittest import mock
    from django.apps import apps
    from django.conf import settings
    from django.contrib.auth.models import User
    from django.db import connection
    from django.test import Client
    if 'prod' in settings.DATABASES['default']['NAME'].lower() or 'DevEmailBackend' not in settings.EMAIL_BACKEND:
        print('STOP: not the development setup'); return
    phone, mail = os.environ['KJ_CONTACT'].split('|'); ten = re.sub(r'\D', '', phone)[-10:]; mail = mail.lower()
    q = connection.ops.quote_name
    def users():
        ids = set(User.objects.filter(email__iexact=mail).values_list('id', flat=True)) | set(User.objects.filter(username__iexact=mail).values_list('id', flat=True))
        with connection.cursor() as c:
            c.execute("SELECT user_id FROM usermanagement_userprofile WHERE phonenumber LIKE %s", ['%' + ten]); ids |= {r[0] for r in c.fetchall()}
        return User.objects.filter(id__in=ids)
    def rows():
        n = 0; P = re.compile(r'e?mails?$|phone|mobile|whatsapp', re.I)
        with connection.cursor() as c:
            for m in apps.get_models():
                for f in m._meta.concrete_fields:
                    if P.search(f.name) and f.get_internal_type() in ('CharField', 'EmailField', 'TextField', 'JSONField') and m._meta.managed:
                        c.execute(f"SELECT COUNT(*) FROM {q(m._meta.db_table)} WHERE CAST({q(f.column)} AS CHAR) LIKE %s OR CAST({q(f.column)} AS CHAR) LIKE %s", [f'%{mail}%', f'%{ten}%'])
                        k = c.fetchone()[0]
                        if k: print(f'KJ   {m._meta.db_table}.{f.column}: {k}'); n += k
        return n
    def show(label):
        us = list(users()); print(f'KJ {label}: {len(us)} account(s)')
        for u in us: print(f"KJ   account #{u.id} joined {u.date_joined:%d %b %Y} staff {u.is_staff} superuser {u.is_superuser} roles {list(u.groups.values_list('name', flat=True))}")
        print('KJ   rows holding this contact:', rows()); return us
    before = show('before')
    if os.environ['KJ_MODE'] == 'look': print('DONE look only'); return
    # free this contact: old accounts keep everything else, only the number / e-mail becomes a dummy
    P = re.compile(r'e?mails?$|phone|mobile|whatsapp', re.I); from django.db import transaction
    if before or rows():
        with transaction.atomic(), connection.cursor() as c:
            nine = 90000   # own range, far above the numbers already given out
            while User.objects.filter(email=f'kahaan.example{nine}@example.com').exists() or User.objects.filter(userprofile__phonenumber__contains=f'10000{nine}').exists(): nine += 1
            dummy_no, dummy_mail = f'10000{nine}', f'kahaan.example{nine}@example.com'
            c.execute('SELECT COUNT(*) FROM auth_user WHERE email=%s', [dummy_mail])
            if c.fetchone()[0]: print('STOP: dummy already used'); return
            n = 0
            for m in apps.get_models():
                for f in m._meta.concrete_fields:
                    if not (P.search(f.name) and f.get_internal_type() in ('CharField', 'EmailField', 'TextField', 'JSONField') and m._meta.managed): continue
                    t, col, pk = q(m._meta.db_table), q(f.column), q(m._meta.pk.column)
                    c.execute(f"SELECT {pk}, CAST({col} AS CHAR) FROM {t} WHERE CAST({col} AS CHAR) LIKE %s OR CAST({col} AS CHAR) LIKE %s", [f'%{mail}%', f'%{ten}%'])
                    for i, v in c.fetchall():
                        v2 = re.sub(re.escape(mail), dummy_mail, v.replace(ten, dummy_no), flags=re.I)
                        c.execute(f"UPDATE {t} SET {col}=%s WHERE {pk}=%s", [v2, i]); n += c.rowcount
            c.execute("UPDATE auth_user SET username=%s WHERE username=%s", [dummy_mail, mail])
        print('KJ 0 contact replaced by a dummy in rows:', n, '| accounts kept:', User.objects.filter(id__in=[u.id for u in before]).count())
    if users().exists(): print('STOP: contact still in use'); return
    if os.environ['KJ_MODE'] == 'clear': show('after'); print('DONE cleared'); return
    from apps.mails_notifications import dev_backend
    from apps.usermanagement.whatsapp_otp import service as wa
    from django.core.mail.backends.smtp import EmailBackend
    real_smtp, real_wa = EmailBackend.send_messages, wa._send_via_netsofters
    sent, got = [], {}
    def smtp(self, ms):
        ok = [m for m in ms if [a.lower() for a in m.recipients()] == [mail]]    # nobody else gets anything
        for m in ms:
            if m not in ok: print('KJ   (a message for another address was held back)')
        r = real_smtp(self, ok) if ok else 0
        for m in ok: print('KJ   e-mail accepted by the mail server:', re.sub(r'\d{6}', '******', m.subject), '| result', r)
        sent.extend(ok); return len(ms)
    def wa_send(p, otp):
        got['otp'] = otp; r = real_wa(p, otp); print('KJ   WhatsApp:', 'accepted by the provider' if r.get('success') else 'NOT sent: ' + re.sub(r'\d{6,}', '…', str(r.get('error'))[:160])); return r
    host = next((h for h in settings.ALLOWED_HOSTS if 'dev' in h and '*' not in h), None) or next(h for h in settings.ALLOWED_HOSTS if '*' not in h)
    C = lambda: Client(HTTP_HOST=host.lstrip('.'), raise_request_exception=False)
    uname = 'kjtest' + secrets.token_hex(3); pw = 'Kj#' + secrets.token_urlsafe(12) + '9a'
    post = lambda c, u, d: c.post(u, json.dumps(d), content_type='application/json', secure=True)
    made = None
    try:
        with mock.patch.object(EmailBackend, 'send_messages', smtp), mock.patch.object(wa, '_send_via_netsofters', wa_send):
            c = C(); r = post(c, '/whatsapp/initiate-register/', {'username': uname, 'phone': phone, 'email': mail, 'password': pw, 'confirm_password': pw, 'reg_type': 'all', 'selected_roles': ['buyer']})
            d = r.json() if 'json' in r.get('Content-Type', '') else {}
            print('KJ 1 sign-up request:', r.status_code, 'success', d.get('success'), '| code sent by', d.get('channel'))
            r = post(c, '/whatsapp/finalize-register/', {'otp': got.get('otp', '')}); d = r.json() if 'json' in r.get('Content-Type', '') else {}
            print('KJ 2 code entered, account made:', r.status_code, 'success', d.get('success'))
            for t in threading.enumerate():
                if t is not threading.current_thread() and not t.daemon: t.join(40)
            time.sleep(8)
            made = User.objects.filter(username=uname).first(); print('KJ 3 account exists:', bool(made), '| password correct', bool(made and made.check_password(pw)))
            print('KJ 4 e-mails delivered to the mail server:', len(sent))
    finally:
        made = User.objects.filter(username=uname).first()
        if made and not made.is_staff:
            uid = made.id; made.delete(); print('KJ 5 test account deleted:', not User.objects.filter(id=uid).exists())
    with connection.cursor() as c:
        c.execute("DELETE FROM mails_notifications_emaillog WHERE recipient_email=%s", [mail]); print('KJ   mail log rows removed:', c.rowcount)
    after = show('after')
    print('DONE')
kj()
