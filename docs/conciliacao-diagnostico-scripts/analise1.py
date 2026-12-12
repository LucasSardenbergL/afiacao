import json, datetime as dt, statistics as st
d = json.load(open('out/extratos.json'))
P = lambda s: dt.datetime.strptime(s, '%d/%m/%Y').date()
print(f"{'emp':10} {'conta':38} {'n':>5} {'conc':>5} {'pend':>5} {'%conc':>6} {'R$ total':>13} {'R$ pend':>13} {'lag_med':>7} {'lag_p90':>7} {'sConc':>12} {'sAtual':>12}")
tot = {}
for k, v in d.items():
    ms = [m for m in v['movs'] if m.get('cSituacao') in ('Conciliado', 'Não conciliado')]
    if not ms: continue
    c = [m for m in ms if m['cSituacao'] == 'Conciliado']; p = [m for m in ms if m['cSituacao'] != 'Conciliado']
    lags = sorted((P(m['dDataConciliacao']) - P(m['dDataLancamento'])).days for m in c if m.get('dDataConciliacao'))
    vt = sum(abs(m['nValorDocumento']) for m in ms); vp = sum(abs(m['nValorDocumento']) for m in p)
    cab = v['cab'] or {}
    lm = st.median(lags) if lags else None; l90 = lags[int(len(lags)*.9)] if lags else None
    print(f"{v['emp']:10} {v['desc'][:38]:38} {len(ms):5} {len(c):5} {len(p):5} {100*len(c)/len(ms):5.0f}% {vt:13,.2f} {vp:13,.2f} {str(lm):>7} {str(l90):>7} {cab.get('nSaldoConciliado',0):12,.2f} {cab.get('nSaldoAtual',0):12,.2f}")
    t = tot.setdefault(v['emp'], [0,0,0,0.0,0.0]); t[0]+=len(ms); t[1]+=len(c); t[2]+=len(p); t[3]+=vt; t[4]+=vp
for e, t in tot.items(): print('TOTAL', e, t[0], 'conc', t[1], 'pend', t[2], f'{100*t[1]/t[0]:.0f}%', f'R${t[3]:,.2f}', f'pend R${t[4]:,.2f}')
