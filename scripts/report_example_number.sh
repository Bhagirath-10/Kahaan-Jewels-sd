#!/usr/bin/env bash
# READ-ONLY: which accounts and records use the example number that our own forms show as a sample (digits counting down)?
#   report_example_number.sh APP_DIR      (looks at live and at development; database SELECTs only)
set -uo pipefail
LIVE="${1:?APP_DIR}"
CODE=$(cat <<'PYEOF'
def kj_run():
    import re
    from django.apps import apps
    from django.contrib.auth.models import User
    from django.utils import timezone
    from apps.usermanagement.models import Dealer, Supplier, UserKYC
    example = ''.join(map(str, range(9, -1, -1)))
    last10 = lambda v: re.sub(r'\D', '', str(v or ''))[-10:]
    when = lambda v: timezone.localtime(v).strftime('%d %b %Y %H:%M') if v else 'never'
    def same(v):
        return any(last10(x) == example for x in v) if isinstance(v, (list, tuple)) else last10(v) == example
    def mask(a):
        name, _, host = (a or '').partition('@')
        words = [w for w in ('test', 'demo', 'dummy', 'example', 'sample', 'qa', 'kahaan', 'abc', 'xyz') if w in (a or '').lower()]
        return f"{name[:4]}***@{host}" + (f" (has the word {', '.join(words)})" if words else '')
    def person_of(o):
        for name in ('user', 'userprofile', 'supplier', 'dealer', 'buyer', 'customer', 'created_by', 'requested_by', 'order'):
            v = getattr(o, name, None) if name in {f.name for f in o._meta.fields} else None
            if v is None: continue
            if isinstance(v, User): return v
            if hasattr(v, '_meta'):
                u = v if isinstance(v, User) else person_of(v)
                if u: return u
    accounts, places = {}, []
    for m in apps.get_models():
        o = m._meta
        if not o.managed or o.proxy: continue
        for f in o.concrete_fields:
            if not re.search(r'phone|mobile|whatsapp|contact_n|company_no$|_no$', f.name, re.I) or f.get_internal_type() not in ('CharField', 'TextField', 'JSONField'): continue
            try:
                hits = [x for x in m._base_manager.filter(**{f'{f.name}__icontains': example[-5:]})[:3000] if same(getattr(x, f.name))]
            except Exception as e:
                print('KJ   could not read', o.label, f.name, type(e).__name__); continue
            if not hits: continue
            places.append((o.label, f.name, len(hits)))
            for x in hits:
                u = person_of(x)
                born = next((getattr(x, n) for n in ('created_at', 'submitted_at', 'registered_at', 'date', 'timestamp') if hasattr(x, n) and hasattr(getattr(x, n), 'hour')), None)
                label = next((str(getattr(x, n)) for n in ('company_name', 'full_name', 'name', 'client_name', 'buyer_name', 'first_name') if getattr(x, n, None)), '')
                accounts.setdefault(u.pk if u else None, []).append(f'{o.label}.{f.name} #{x.pk} {label!r} {when(born) if born else ""}')
    print('KJ places with this number:', places or 'none')
    for pk, lines in accounts.items():
        u = User.objects.filter(pk=pk).first() if pk else None
        if not u:
            print('KJ records without an account:'); [print('KJ     ', l) for l in lines[:25]]; continue
        p = getattr(u, 'userprofile', None)
        s, d = (Supplier.objects.filter(userprofile=p).first(), Dealer.objects.filter(userprofile=p).first()) if p else (None, None)
        print(f"KJ ACCOUNT {u.pk}: name {u.get_full_name()!r} | address {mask(u.email)} | roles {sorted(u.groups.values_list('name', flat=True))} | staff {u.is_staff} super {u.is_superuser} active {u.is_active}")
        print(f"KJ    joined {when(u.date_joined)} | last sign-in {when(u.last_login)} | e-mail confirmed {getattr(p, 'email_verified', None)} | mobile confirmed by code {getattr(p, 'mobile_verified', None)} | profile complete {getattr(p, 'profile_completed', None)}")
        if s: print(f"KJ    supplier #{s.pk} {s.company_name!r} contact {s.contact_person_name!r} approved {s.is_approved} KYC {s.kyc_status} | GST {'yes' if s.gst_number else 'no'} PAN {'yes' if s.pan_number else 'no'} bank {'yes' if s.bank_account_number else 'no'} | city {s.city}")
        if d: print(f"KJ    dealer #{d.pk} {d.company_name!r} approved {d.is_approved} | city {d.city}")
        if p: print(f"KJ    identity papers {UserKYC.objects.filter(userprofile=p).count()} | records that belong to the account:", end=' ')
        own = []
        for r in list(User._meta.related_objects) + ([x for x in type(p)._meta.related_objects] if p else []) + ([x for x in Supplier._meta.related_objects] if s else []):
            base = u if r.model is User else p if p and r.model is type(p) else s
            try: n = r.related_model._base_manager.filter(**{r.field.name: base}).count()
            except Exception: continue
            if n: own.append(f'{r.related_model._meta.object_name} {n}')
        print(', '.join(own) or 'none')
        for l in lines[:12]: print('KJ      number stands in', l)
kj_run()
PYEOF
)
DEV=$(pm2 jlist 2>/dev/null | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('-dev')),''))")
for pair in "LIVE WEBSITE|$LIVE" "DEVELOPMENT WEBSITE|$DEV"; do
  dir=${pair#*|}; echo; echo "## ${pair%%|*}"
  [ -d "$dir/.git" ] || { echo "folder not found"; continue; }
  ( cd "$dir"; PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
    REDIS_PORT=1 nice -n 19 "$PY" manage.py shell <<< "$CODE" 2>&1 | grep -E '^(KJ|[A-Za-z_.]+(Error|Exception))' )
done
echo "EXAMPLE NUMBER DONE"
