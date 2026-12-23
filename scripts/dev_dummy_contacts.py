def kj_main():
    import os, re, datetime, json
    from zoneinfo import ZoneInfo
    from django.apps import apps
    from django.conf import settings
    from django.contrib.auth.models import User
    from django.db import connection, transaction
    from django.db.models import Q
    name = settings.DATABASES['default']['NAME']
    if name == os.environ['KJ_NOT_DB'] or 'prod' in name.lower():
        print('STOP: wrong database'); return
    EM = re.compile(r"[A-Za-z0-9._%+'\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}")
    PH = re.compile(r'\+?\d[\d\s\-()]{5,}\d')
    OWN = re.compile(r'@((.*\.)?example\.(com|net|org)|.*\.(test|invalid|example)|(.*\.)?kahaanjewels\.com)$', re.I)
    DUM = re.compile(r'^(?:91)?10000(\d{5})$')
    dig = lambda v: re.sub(r'\D', '', str(v))
    q = connection.ops.quote_name
    # which columns
    E = re.compile(r'e?mails?$|^email$', re.I); P = re.compile(r'(phone|mobile|whatsapp)(_?(no|number|num))?$|phones$|phonenumber', re.I)
    SKIP = {('ordermanagement_invoicesettings', 'support_email'), ('mails_notifications_emaillog', 'from_email')}
    TEXT = ('CharField', 'EmailField', 'TextField', 'JSONField')
    MOB = re.compile(r'(?<![\d.])(?:\+?91[\s-]?)?[6-9]\d{9}(?![\d.])')
    WHOLE = {('usermanagement_deleteduser', 'data_dump'), ('frontend_kj_delux', 'all_details')}   # copies of whole records
    cols, texts, js = [], [], set()
    for m in apps.get_models():
        o = m._meta
        if not o.managed or o.proxy: continue
        for f in o.concrete_fields:
            if f.get_internal_type() not in TEXT: continue
            key = (o.db_table, f.column)
            if f.get_internal_type() == 'JSONField': js.add(key)
            if key in SKIP: continue
            if E.search(f.name): cols.append((*key, 'e'))
            elif P.search(f.name): cols.append((*key, 'p'))
            else: texts.append(key)
    cols.append(('auth_user', 'username', 'u'))
    # who is kept
    day0 = datetime.datetime.now(ZoneInfo('Asia/Kolkata')).replace(hour=0, minute=0, second=0, microsecond=0)
    kept = User.objects.filter(Q(date_joined__gte=day0) | Q(is_staff=True) | Q(is_superuser=True) |
                               Q(groups__name__in=['superadmin', 'subadmin', 'SEO', 'Management'])).distinct()
    ids = list(kept.values_list('id', flat=True))
    keep_e = {e.lower() for u in kept for e in (u.email, u.username) if e and '@' in e}
    keep_p = set()
    with connection.cursor() as c:
        for t, col in (('usermanagement_userprofile', 'phonenumber'), ('access_staffprofile', 'phone_number')):
            if ids:
                c.execute(f"SELECT {q(col)} FROM {q(t)} WHERE user_id IN ({','.join(map(str, ids))}) AND {q(col)}<>''")
                keep_p |= {dig(r[0])[-10:] for r in c.fetchall()}
    print(f"KJ kept accounts: {len(ids)} (joined today {kept.filter(date_joined__gte=day0).count()}, team {kept.filter(date_joined__lt=day0).count()})")
    emap, pmap = {}, {}
    def real_e(a): return not OWN.search(a) and a.lower() not in keep_e
    def real_p(v):
        d = dig(v); return len(d) >= 7 and not DUM.match(d) and d[-10:] not in keep_p
    def load(c, t, col):
        c.execute(f"SELECT DISTINCT BINARY {q(col)} FROM {q(t)} WHERE {q(col)} IS NOT NULL AND {q(col)}<>''")
        return [r[0].decode('utf-8', 'replace') if isinstance(r[0], (bytes, bytearray)) else str(r[0]) for r in c.fetchall()]
    def update(c, t, col, new, old):
        if (t, col) in js:   # a JSON column never equals a plain string
            c.execute(f"UPDATE {q(t)} SET {q(col)}=%s WHERE CAST({q(col)} AS CHAR)=%s", [new, old])
        else:
            c.execute(f"UPDATE {q(t)} SET {q(col)}=%s WHERE {q(col)}=%s AND BINARY {q(col)}=%s", [new, old, old])
        return c.rowcount
    def left(kind, v):
        return any(real_p(x.group()) for x in PH.finditer(v)) if kind == 'p' else any(real_e(x.group()) for x in EM.finditer(v))
    with transaction.atomic():
        with connection.cursor() as c:
            data = {k: load(c, k[0], k[1]) for k in cols}
            # continue numbering after dummies that already exist
            ne = max([0] + [int(x) for vs in data.values() for v in vs for x in re.findall(r'kahaan\.example(\d+)@', v)])
            np = max([0] + [int(x.group(1)) for vs in data.values() for v in vs for x in [DUM.match(dig(v))] if x])
            start = (ne, np)
            def new_e(m):
                a = m.group()
                if not real_e(a): return a
                return emap.setdefault(a.lower(), f"kahaan.example{start[0] + len(emap) + 1}@example.com")
            def new_p(m):
                a = m.group()
                if not real_p(a): return a
                d = dig(a); n = pmap.setdefault(d[-10:], f"10000{start[1] + len(pmap) + 1:05d}")
                return ('+91' + n) if a.startswith('+') else ('91' + n if len(d) > 10 else n)
            total = 0
            for (t, col, kind), vals in data.items():
                rows = 0
                for v in vals:
                    n = PH.sub(new_p, v) if kind == 'p' else EM.sub(new_e, v)
                    if n != v:
                        rows += update(c, t, col, n, v)
                total += rows
                if rows: print(f"KJ {t}.{col}: {rows} rows")
            print(f"KJ total rows {total}; different e-mails {len(emap)}, different numbers {len(pmap)}")
            if len(pmap) + start[1] > 99999: raise RuntimeError('too many numbers')
            remain = sum(left(k[2], v) for k in cols for v in load(c, k[0], k[1]))
            print(f"KJ old contacts left in contact fields: {remain}")
            c.execute("SELECT COUNT(*) FROM auth_user WHERE id IN (%s)" % (','.join(map(str, ids)) or '0')); print('KJ kept accounts still present:', c.fetchone()[0])
            # other text that mentions a contact: known old e-mails everywhere, every contact in record copies
            known = lambda m: emap.get(m.group().lower(), m.group())
            for t, col in texts:
                whole = (t, col) in WHOLE
                c.execute(f"SELECT DISTINCT CAST({q(col)} AS CHAR) FROM {q(t)} WHERE {q(col)} LIKE '%%@%%.%%'" if not whole else f"SELECT DISTINCT CAST({q(col)} AS CHAR) FROM {q(t)} WHERE {q(col)} IS NOT NULL", [])
                rows = 0; over = 0
                for (v,) in c.fetchall():
                    v = str(v); n = MOB.sub(new_p, EM.sub(new_e, v)) if whole else EM.sub(known, v)
                    if n != v:
                        if update(c, t, col, n, v): rows += 1
                        else: over += 1
                if rows or over: print(f"KJ text {t}.{col}: {rows} rows" + (f", {over} NOT changed" if over else ''))
                remain += over
            if remain: raise RuntimeError('old contacts left; rolled back')
        if os.environ['KJ_MODE'] != 'apply':
            transaction.set_rollback(True)
    print('DONE', 'committed' if os.environ['KJ_MODE'] == 'apply' else 'rehearsal only, nothing changed')
kj_main()
