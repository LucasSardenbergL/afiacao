import omie, json, glob
ATIVAS = {}
for emp in ['colacor','colacor_sc','oben']:
    f = [x for x in glob.glob(f'cache/{emp}_ListarContasCorrentes_*')][0]
    for c in json.load(open(f))['ListarContasCorrentes']:
        if c.get('inativo') != 'S': ATIVAS.setdefault(emp, []).append((c['nCodCC'], c['tipo'], c['descricao']))
# 90 dias em 3 janelas mensais (evita resposta gigante)
JAN = [('13/09/2026','12/10/2026'),('13/10/2026','12/11/2026'),('13/11/2026','12/12/2026')]
res = {}
for emp, ccs in ATIVAS.items():
    for cc, tipo, desc in ccs:
        movs = []; erro = None; cab = None
        for a, b in JAN:
            r = omie.call(emp, 'financas/extrato', 'ListarExtrato', {'nCodCC': cc, 'dPeriodoInicial': a, 'dPeriodoFinal': b})
            if 'faultstring' in r: erro = r['faultstring']; continue
            cab = {k: v for k, v in r.items() if not isinstance(v, list)}
            movs += r.get('listaMovimentos', [])
        res[f'{emp}|{cc}'] = {'emp': emp, 'cc': cc, 'tipo': tipo, 'desc': desc, 'erro': erro, 'cab': cab, 'movs': movs}
        print(emp, cc, tipo, desc, len(movs), 'ERRO:'+str(erro)[:120] if erro else '')
json.dump(res, open('out/extratos.json','w'), ensure_ascii=False)
