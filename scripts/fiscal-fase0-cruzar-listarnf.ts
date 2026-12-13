// fiscal-fase0-cruzar-listarnf.ts — cruzamento OFFLINE (sem rede, sem banco) da Fase 0 / PR0.1:
// ListarNF de hoje × espelho venda_items_history × títulos do CR (fin_contas_receber). Só lê arquivos.
//
// Gere os 3 insumos num diretório <dir> (no Mac):
//   bun scripts/fiscal-fase0-omie-nfe.ts listar 21/10/2025 11/12/2026 > <dir>/listar-all.jsonl
//   ~/.config/afiacao/psql-ro -q -At -F, -v ON_ERROR_STOP=1 -c "select nfe_chave_acesso, nfe_numero::bigint, data_emissao,
//     count(*), sum(quantidade), sum(valor_total) from venda_items_history where empresa='OBEN' group by 1,2,3" > <dir>/vih.csv
//   ~/.config/afiacao/psql-ro -q -At -F, -v ON_ERROR_STOP=1 -c "select nullif(regexp_replace(numero_documento_fiscal,'\D','','g'),'')::bigint,
//     min(data_emissao), sum(valor_documento), bool_and(ausente_omie_desde is not null or status_titulo='CANCELADO')
//     from fin_contas_receber where company='oben' and coalesce(numero_documento_fiscal,'')<>'' group by 1" > <dir>/cr.csv
// Depois: bun scripts/fiscal-fase0-cruzar-listarnf.ts <dir>   → tabela por mês e TRI_FIM_OK. Exit 1 se a listagem
// não terminou em FIM_OK (retrato parcial nunca vira cobertura).
import { readFileSync } from 'node:fs';
const S = process.argv[2];
if (!S) { console.error("uso: bun scripts/fiscal-fase0-cruzar-listarnf.ts <dir>"); process.exit(2); }
const lin = readFileSync(`${S}/listar-all.jsonl`,'utf8').split('\n').filter(l=>l.startsWith('{')).map(l=>JSON.parse(l));
if (!readFileSync(`${S}/listar-all.jsonl`,'utf8').includes('FIM_OK')) { console.error('listagem incompleta'); process.exit(1); }
const vih = new Map<string, {n:number; itens:number; qtd:number; vprod:number}>();
for (const l of readFileSync(`${S}/vih.csv`,'utf8').trim().split('\n')) { const [ch,n,,it,q,v]=l.split(','); vih.set(ch,{n:+n,itens:+it,qtd:+q,vprod:+v}); }
const cr = new Map<number,{dt:string; valor:number; aus:boolean}>();
for (const l of readFileSync(`${S}/cr.csv`,'utf8').trim().split('\n')) { const [n,dt,v,a]=l.split(','); if(n) cr.set(+n,{dt,valor:+v,aus:a==='t'}); }
const mes = (d:string)=>{const [,mm,yy]=d.split('/');return `${yy}-${mm}`};
type Acc={listar:number; canc:number; vNF:number; noVih:number; vNFnoVih:number; noCr:number; itensDif:number; vprodDif:number};
const por = new Map<string,Acc>(); const tot:Acc={listar:0,canc:0,vNF:0,noVih:0,vNFnoVih:0,noCr:0,itensDif:0,vprodDif:0};
const vistas = new Set<string>(); const finNFe:Record<string,number>={}; let semChave=0;
for (const r of lin) {
  if (!r.chave) { semChave++; continue; }
  if (vistas.has(r.chave)) continue; vistas.add(r.chave);
  finNFe[r.finNFe]=(finNFe[r.finNFe]??0)+1;
  if (String(r.finNFe) !== "1") continue; // escopo da fase: só NF-e de venda NORMAL (ajuste/complementar/devolução fora)
  const m = mes(r.dEmi); const a = por.get(m) ?? {listar:0,canc:0,vNF:0,noVih:0,vNFnoVih:0,noCr:0,itensDif:0,vprodDif:0}; por.set(m,a);
  for (const x of [a,tot]) {
    if (r.cancelada) { x.canc++; continue; }
    x.listar++; x.vNF += r.vNF ?? 0;
    const v = vih.get(r.chave);
    if (v) { x.noVih++; x.vNFnoVih += r.vNF ?? 0; if (v.itens !== r.nItens) x.itensDif++; if (Math.abs(v.vprod-(r.vProd??0))>0.05) x.vprodDif++; }
    if (cr.has(r.nNF)) x.noCr++;
  }
}
const espelhoForaDaListagem = [...vih.keys()].filter(k=>!vistas.has(k)).length;
console.log('mes | listarNF_validas | canceladas | no_espelho | pct_chave | pct_vNF | com_titulo_CR | espelho_itens≠ | espelho_vProd≠');
for (const [m,a] of [...[...por.entries()].sort(), ['TOTAL', tot] as [string, Acc]]) console.log([m,a.listar,a.canc,a.noVih,(100*a.noVih/a.listar).toFixed(1),(100*a.vNFnoVih/a.vNF).toFixed(1),a.noCr,a.itensDif,a.vprodDif].join(' | '));
console.log('vNF_total', tot.vNF.toFixed(0), 'vNF_no_espelho', tot.vNFnoVih.toFixed(0), 'finNFe', JSON.stringify(finNFe), 'sem_chave', semChave, 'espelho_fora_da_listagem', espelhoForaDaListagem);
console.log('TRI_FIM_OK');
