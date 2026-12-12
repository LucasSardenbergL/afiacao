import json, datetime as dt, collections, re
bk=json.load(open('out/casamento_oben.json')); om=json.load(open('out/omie_oben_out.json'))
T=[l.rstrip('\n').split('|') for l in open('out/titulos_oben.txt') if l.strip()]
tit=[dict(t=t[0],id=t[1],venc=dt.date.fromisoformat(t[2]),v=int(t[3]),st=t[4]) for t in T]
def mask(desc):
    d=re.sub(r'\d','#',desc); w=d.split()
    return ' '.join(x if (x.isupper() and len(x)<=8 and x in ('PIX','ENVIADO','RECEBIDO','BOLETO','PAGO','DESC','DP','BAIXA','TAR','JR','MORA','TIT','PG','BOLETOS','RECEBIDOS','DESCONTO','DUPLIC','BX','QR','CODE','PARCIAL','GIRO','PARCELA','DA','REC','FED','EST','DARF')) else (x[:2]+'*' if x[0].isalpha() else x) for x in w)
res=[b for b in bk if not b['m'] or b['m'][0].startswith('4')]
out=collections.defaultdict(list)
for b in res:
    d=dt.date.fromisoformat(b['d']); tt='P' if b['s']=='D' else 'R'
    c=[t for t in tit if t['t']==tt and t['v']==b['v'] and abs((t['venc']-d).days)<=20]
    tag = 'título com mesmo valor (±20d venc): ' + ','.join(sorted(set(t['st'] for t in c))) if c else 'nenhum título mesmo valor'
    out[b['cat']].append((b['d'],b['s'],b['v']/100,mask(b['desc']),tag))
for k,v in out.items():
    print('==',k,len(v)); cnt=collections.Counter(x[4] for x in v); print('  ',dict(cnt))
    for x in v[:4]: print('   ',x)
# Omie sem par: boletos recebidos
ob=[o for o in om if not o['used'] and o['s']=='C' and '2026-10-01'<=o['d']<='2026-10-30']
print('Omie créditos sem par no banco out/26:',len(ob),'R$',sum(o['v'] for o in ob)/100)
print(collections.Counter(o['obs'][:60] for o in ob).most_common(5))
