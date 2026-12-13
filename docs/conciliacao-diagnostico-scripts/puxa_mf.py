import omie, json, sys
# Movimentos financeiros (título+baixa+movCC+conciliação) com pagamento nos últimos 90 dias
res = {}
for emp in ['colacor','colacor_sc','oben']:
    regs = []; pag = 1
    while pag < 400:
        r = omie.call(emp, 'financas/mf', 'ListarMovimentos', {'nPagina': pag, 'nRegPorPagina': 500, 'dDtPagtoDe': '13/09/2026', 'dDtPagtoAte': '12/12/2026'})
        if 'faultstring' in r: print(emp, pag, 'ERRO', str(r['faultstring'])[:200]); break
        m = r.get('movimentos', [])
        if not m: break
        regs += m
        if pag == 1: print(emp, 'tot_pag', r.get('nTotPaginas'), 'tot_reg', r.get('nTotRegistros'), flush=True)
        pag += 1
    res[emp] = regs; print(emp, 'baixados', len(regs), flush=True)
json.dump(res, open('out/mf_pagos.json','w'), ensure_ascii=False)
