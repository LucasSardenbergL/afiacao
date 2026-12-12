import json, datetime as dt, collections, itertools, sys
sys.path.insert(0,'.'); from ofx_cat import cat
P=lambda s: dt.datetime.strptime(s,'%d/%m/%Y').date()
ex=json.load(open('out/extratos.json'))['oben|8693825504']['movs']
om=[]
for m in ex:
    if m.get('cSituacao') not in ('Conciliado','Não conciliado'): continue
    d=P(m['dDataLancamento'])
    if not (dt.date(2026,9,28)<=d<=dt.date(2026,11,4)): continue
    v=round(m['nValorDocumento']*100); s='C' if v>0 else 'D'
    om.append(dict(id=m['nCodLancamento'],d=d,v=abs(v),s=s,orig=m.get('cOrigem'),tipo=m.get('cTipoDocumento'),cli=m.get('cRazCliente') or m.get('cDesCliente'),doc=m.get('cDocCliente'),obs=m.get('cObservacoes',''),cat=m.get('cDesCategoria'),used=False))
bk=[]
for l in open('out/ofx_oben.txt'):
    if not l.strip(): continue
    data,s,v,desc,doc,idb=l.rstrip('\n').split('|')
    bk.append(dict(d=dt.date.fromisoformat(data),s=s,v=int(v),desc=desc,cat=cat(s,desc),m=None))
inout=lambda o: dt.date(2026,10,1)<=o['d']<=dt.date(2026,10,30)
def take(b,os_,how):
    for o in os_: o['used']=True
    b['m']=(how,[o['id'] for o in os_])
# 1 exato
for b in bk:
    c=[o for o in om if not o['used'] and o['s']==b['s'] and o['v']==b['v'] and o['d']==b['d']]
    if len(c)>=1: take(b,c[:1],'1 exato valor+data' + (' (único)' if len(c)==1 else ' (ambíguo)'))
# 2 valor exato data ±3
for b in bk:
    if b['m']: continue
    c=[o for o in om if not o['used'] and o['s']==b['s'] and o['v']==b['v'] and abs((o['d']-b['d']).days)<=3]
    if c: take(b,[min(c,key=lambda o:abs((o['d']-b['d']).days))],'2 valor exato, data ±3')
# 3 grupo mesma data..-3 dias somando exato
def subset(cands,target):
    cands=cands[:30]; reach={0:[]}
    for o in cands:
        if len(reach)>300000: return None
        for s,lst in list(reach.items()):
            t=s+o['v']
            if t<=target and t not in reach: reach[t]=lst+[o]
        if target in reach: return reach[target]
    return None
for b in bk:
    if b['m']: continue
    c=[o for o in om if not o['used'] and o['s']==b['s'] and 0<=(b['d']-o['d']).days<=3]
    for win in (0,1,3):
        cc=[o for o in c if (b['d']-o['d']).days<=win]
        r=subset(cc,b['v'])
        if r and len(r)>1: take(b,r,'3 grupo cuja soma bate'); break
# 4 aproximado ±10% e ±3d (só sugestão)
for b in bk:
    if b['m']: continue
    c=[o for o in om if not o['used'] and o['s']==b['s'] and abs(o['v']-b['v'])<=0.10*b['v'] and abs((o['d']-b['d']).days)<=3]
    if c: take(b,[min(c,key=lambda o:abs(o['v']-b['v']))],'4 aproximado (±10%, ±3d) — sugestão')
res=collections.defaultdict(lambda:[0,0]); tot=sum(b['v'] for b in bk)
for b in bk:
    k=b['m'][0] if b['m'] else '5 sem candidato no Omie'; res[k][0]+=1; res[k][1]+=b['v']
for k in sorted(res): print(f'{k:42} {res[k][0]:4} R$ {res[k][1]/100:>12,.2f} {100*res[k][1]/tot:5.1f}%')
print('--- resíduo (4+5) por tipo de linha bancária')
r2=collections.defaultdict(lambda:[0,0])
for b in bk:
    if b['m'] and not b['m'][0].startswith('4'): continue
    r2[(b['s'],b['cat'])][0]+=1; r2[(b['s'],b['cat'])][1]+=b['v']
for k,(n,v) in sorted(r2.items(),key=lambda x:-x[1][1]): print(f'{k[0]} {k[1]:45} {n:4} R$ {v/100:>12,.2f}')
oct_om=[o for o in om if inout(o)]
print('--- Omie out/26 Itaú Oben:',len(oct_om),'lanc; sem par no banco:',sum(not o['used'] for o in oct_om), f"R$ {sum(o['v'] for o in oct_om if not o['used'])/100:,.2f}")
r3=collections.Counter((o['s'],o['orig'],o['tipo']) for o in oct_om if not o['used'])
for k,n in r3.most_common(15): print(' ',k,n)
json.dump([dict(b,d=str(b['d'])) for b in bk],open('out/casamento_oben.json','w'),ensure_ascii=False,default=str)
json.dump([dict(o,d=str(o['d'])) for o in om],open('out/omie_oben_out.json','w'),ensure_ascii=False,default=str)
