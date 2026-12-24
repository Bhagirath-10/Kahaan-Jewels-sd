#!/usr/bin/env bash
# READ-ONLY: opens the main pages of the DEVELOPMENT site the way a visitor does (GET only) and checks
# every style, script and picture they use, the new design sections, and errors logged since the restart.
set -uo pipefail
INFO=$(pm2 jlist | python3 -c "
import json,sys
p=next(p for p in json.load(sys.stdin) if p['name'].endswith('-dev')); e=p['pm2_env']
print(e.get('pm_cwd','')); print(e.get('pm_err_log_path','')); print(int(e.get('pm_uptime',0)/1000)); print(e.get('status'))")
DIR=$(sed -n 1p <<<"$INFO"); ERR=$(sed -n 2p <<<"$INFO"); UP=$(sed -n 3p <<<"$INFO")
cd "$DIR" || exit 1
PORT=$(grep -E "^\s*bind\s*=" gunicorn-cfg.py | head -1 | sed -E "s/.*:([0-9]+).*/\1/")
SITE=$(grep -RlE "[:/]${PORT}([^0-9]|$)" /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null | xargs -r grep -hE '^\s*server_name' | sed -E 's/^\s*server_name//; s/;//' | tr ' ' '\n' | grep -v '^$' | sort -u)
echo "site names: $(echo $SITE)"
echo "code $(git rev-parse --short HEAD) | app $(sed -n 4p <<<"$INFO") | restarted $(TZ=Asia/Kolkata date -d "@$UP" '+%d %b %H:%M IST')"
LIVEDIR=$(pm2 jlist | python3 -c "
import json,sys
print(next((p['pm2_env'].get('pm_cwd','') for p in json.load(sys.stdin) if p['name'].endswith('_production')),''))") SITES="$(echo $SITE)" SITE="http://127.0.0.1:$PORT" python3 - <<'PY'
import os,re,time,urllib.request,urllib.error,concurrent.futures as cf
from urllib.parse import urljoin
B=os.environ['SITE']
def get(u,body=False):
    t=time.time()
    try:
        r=urllib.request.urlopen(urllib.request.Request(u,headers={'User-Agent':'Mozilla/5.0 (release check)'}),timeout=40); d=r.read(); return r.status,r.geturl(),d,time.time()-t
    except urllib.error.HTTPError as e: return e.code,u,b'',time.time()-t
    except Exception as e: return type(e).__name__,u,b'',time.time()-t
pages=['/','/new-home/','/about-us/','/faqs/','/blogs/','/services/','/contact-us/','/login/','/register/','/diamonds/','/lab-grown-diamonds/','/jewellery/','/shipping-returns/','/return-policy/','/cart/','/sitemap.xml']
assets={}; home=''
for p in pages:
    c,u,d,t=get(B+p); h=d.decode('utf8','replace')
    if p=='/': home=h
    a=set(re.findall(r'''(?:src|href|poster)=["'](/(?:static|media)/[^"'?#]+)''',h))|set(re.findall(r'''url\(["']?(/(?:static|media)/[^"')?#]+)''',h))
    for x in a: assets.setdefault(x,p)
    print(f'{p} {c} {t:.1f}s {len(d)//1024}KB files {len(a)} header {"kjf-header" in h} footer {"kjf-ft" in h}'+('' if u==B+p else ' -> '+u.replace(B,'')))
css=[x for x in assets if x.endswith('.css') and ('kj-figma' in x or '/premium/' in x)]
for x in css:
    c,u,d,t=get(B+x); s=d.decode('utf8','replace'); print('style file',x.split('/')[-1],c,len(d)//1024,'KB')
    for m in re.findall(r'''url\(["']?([^"')?#]+)''',s):
        if not m.startswith(('data:','http')): assets.setdefault(urljoin(x,m),'style file')
with cf.ThreadPoolExecutor(4) as ex: res=list(ex.map(lambda x:(x,get(B+x)[0]),assets))
bad=[(x,c) for x,c in res if c!=200]
print('files checked',len(res),'| not found',len(bad))
for x,c in bad[:40]:
    print('  ',c,x,'on',assets[x])
    if x.startswith('/media/'):
        n=os.path.basename(x).rsplit('.',1)[0]; L=os.environ.get('LIVEDIR','')
        for w,b in (('dev','.'),('live',L)):
            d=os.path.join(b,os.path.dirname(x)[1:]); print('       in',w+':',[f for f in (os.listdir(d) if b and os.path.isdir(d) else []) if f.startswith(n[:22])][:4])
print('== the same files through the public web server (nginx)')
import subprocess
for host in os.environ.get('SITES','').split():
    if '.' not in host or host[0].isdigit(): continue
    def pub(x):
        o=subprocess.run(['curl','-sk','-o','/dev/null','-m','25','--resolve',host+':443:127.0.0.1','-w','%{http_code}','https://'+host+x],capture_output=True,text=True); return o.stdout or 'ERR'
    with cf.ThreadPoolExecutor(4) as ex: rp=list(ex.map(lambda x:(x,pub(x)),['/','/new-home/','/login/','/jewellery/','/blogs/']+[x for x in assets if x.startswith('/static/')]))
    b2=[(x,c) for x,c in rp if c!='200']; print(host.split('.')[0]+'.…','checked',len(rp),'| failed',len(b2)); [print('  ',c,x) for x,c in b2[:15]]
print('== parts of the home page that load a moment later')
for n,u in sorted(set(re.findall(r'''data-([a-z-]*url)=["'](/[^"']+)''',home))):
    c,_,d,t=get(B+u); print('  ',n,u[:70],c,f'{t:.1f}s',len(d),'bytes','| videos title' if b'Diamond Stories' in d else '')
print('== new sections on the home page')
import html as H
txt=H.unescape(re.sub(r'\s+',' ',re.sub(r'<[^>]+>',' ',home)))
for m in ['A Trusted Diamond Marketplace','KJ LUXE','Discover Diamonds','Our Story','Explore Diamond Jewellery by Category','Jewellery to Adore','Why Choose Kahaan Jewels','Showcase','Shopping Policies','The Kahaan Difference','Discover the World of Kahaan','Craftsmanship','Trusted by Diamond Buyers','Latest From Our Journal']:
    print('  ',m,':', m.lower() in txt.lower())
print('   broken template marks:', len(re.findall(r'\{%|\{\{|%\}',home)))
PY
echo "== e-mail protection"
PY=python3; for c in venv/bin/python .venv/bin/python env/bin/python; do [ -x "$c" ] && PY="$c" && break; done
nice -n 19 "$PY" manage.py shell -c "
from django.conf import settings as s
print('protected e-mail sending:', s.EMAIL_BACKEND.rsplit('.',1)[-1], '| WhatsApp ready:', bool(s.WHATSAPP_SECURITY_KEY) and '/v3/' in s.WHATSAPP_API_URL)" 2>/dev/null | tail -1
echo "== error log since the restart"
[ "$(stat -c %Y "$ERR" 2>/dev/null || echo 0)" -gt "$UP" ] && tail -n 400 "$ERR" | grep -E "Error|Exception|Traceback" | sed -E 's/[0-9]{8,}/#/g; s/[^ ]+@[^ ]+/@/g' | tail -8 | cut -c1-200 || echo "nothing written"
