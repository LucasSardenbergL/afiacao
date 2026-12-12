# Cliente Omie SOMENTE LEITURA com cache local. Descartável.
import json, hashlib, os, sys, time, urllib.request, urllib.error, re
BASE = os.path.dirname(os.path.abspath(__file__))
CACHE = os.path.join(BASE, 'cache')
EMPRESAS = {'colacor': 'OMIE_COLACOR', 'colacor_sc': 'OMIE_COLACOR_SC', 'oben': 'OMIE_OBEN'}
LEITURA = re.compile(r'^(Listar|Consultar|Pesquisar|Obter|Resumo)')
_last = [0.0]
def creds(emp):
    p = os.path.expanduser(f'~/.config/afiacao/omie-{emp}.env'); d = {}
    for l in open(p):
        if '=' in l: k, v = l.strip().split('=', 1); d[k] = v.strip().strip('"')
    pre = EMPRESAS[emp]; return d[pre + '_APP_KEY'], d[pre + '_APP_SECRET']
def call(emp, path, metodo, param, refresh=False):
    if not LEITURA.match(metodo): raise SystemExit(f'BLOQUEADO: {metodo} não é leitura')
    key = hashlib.sha256(json.dumps([emp, path, metodo, param], sort_keys=True).encode()).hexdigest()[:24]
    f = os.path.join(CACHE, f'{emp}_{metodo}_{key}.json')
    if os.path.exists(f) and not refresh: return json.load(open(f))
    k, s = creds(emp)
    body = json.dumps({'call': metodo, 'app_key': k, 'app_secret': s, 'param': [param]}).encode()
    for tent in range(4):
        dt = time.time() - _last[0]
        if dt < 0.6: time.sleep(0.6 - dt)
        _last[0] = time.time()
        req = urllib.request.Request(f'https://app.omie.com.br/api/v1/{path}/', body, {'Content-Type': 'application/json'})
        try:
            r = json.load(urllib.request.urlopen(req, timeout=90)); break
        except urllib.error.HTTPError as e:
            txt = e.read().decode('utf-8', 'replace')
            try: r = json.loads(txt)
            except Exception: r = {'faultstring': txt[:500], 'http': e.code}
            fs = str(r.get('faultstring', ''))
            if e.code in (425, 429, 503) or 'REDUNDANT' in fs.upper() or 'consumo' in fs.lower():
                time.sleep(5 * (tent + 1)); continue
            break
    json.dump(r, open(f, 'w'), ensure_ascii=False)
    return r
if __name__ == '__main__':
    emp, path, metodo = sys.argv[1:4]; param = json.loads(sys.argv[4]) if len(sys.argv) > 4 else {}
    print(json.dumps(call(emp, path, metodo, param), ensure_ascii=False)[:3000])
