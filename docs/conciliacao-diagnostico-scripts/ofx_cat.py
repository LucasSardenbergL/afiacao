import re, collections
L=[l.rstrip('\n').split('|') for l in open('out/ofx_oben.txt') if l.strip()]
def cat(s,d):
    d=d.upper()
    rules=[('BOLETOS RECEBI','Crédito agregado de cobrança (boletos)'),('DESC DP BAIXA','Desconto de duplicatas: baixa'),('BX TIT DESC','Desconto de duplicatas: baixa'),
    ('TIT DESC PG','Desconto de duplicatas: título pago'),('DESCONTO DUPLI','Desconto de duplicatas: crédito'),('JR MORA DESC','Desconto de duplicatas: juros de mora'),
    ('TAR','Tarifa bancária'),('GIRO','Capital de giro (empréstimo)'),('REC FED','Tributo federal (DARF) / estorno'),('RENDIMENTO','Rendimento aplicação'),
    ('PIX ENVIADO','PIX enviado'),('PIX RECEBIDO','PIX recebido'),('PIX QR','PIX recebido'),('BOLETO PAGO','Boleto pago (fornecedor)'),('PAGAMENTO','Pagamentos diversos')]
    for k,v in rules:
        if k in d: return v
    return 'Outro'
agg=collections.defaultdict(lambda:[0,0])
for data,s,v,desc,doc,idb in L:
    k=(s,cat(s,desc)); agg[k][0]+=1; agg[k][1]+=int(v)
tot=sum(a[1] for a in agg.values())
for (s,c),(n,v) in sorted(agg.items(), key=lambda x:-x[1][1]): print(f'{s} {c:45} {n:4} R$ {v/100:>12,.2f} {100*v/tot:5.1f}%')
print('total', len(L), f'R$ {tot/100:,.2f}')
