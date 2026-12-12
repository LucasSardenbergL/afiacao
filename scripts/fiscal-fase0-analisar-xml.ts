// fiscal-fase0-analisar-xml.ts — análise OFFLINE (sem rede, sem banco) da amostra do PR0.2 da Fase 0
// (pré-registro em docs/historico/fiscal-fase0-medicao.md). Só lê arquivos de <dir>:
//   amostra.json  — [{ch, estrato, nIdNF}] (seleção determinística do pré-registro)
//   xml.jsonl     — saída de `bun scripts/fiscal-fase0-omie-nfe.ts xml <nIdNF…>` (terminada em FIM_OK)
//   vih_itens.psv — ~/.config/afiacao/psql-ro -q -At -F'|' -v ON_ERROR_STOP=1 -c "select nfe_chave_acesso, sku_codigo,
//                   quantidade, valor_total, raw_data->'prod'->>'vICMS', raw_data->'prod'->>'nCMCTotal'
//                   from venda_items_history where empresa='OBEN'"
// Uso: bun scripts/fiscal-fase0-analisar-xml.ts <dir>  → contagens e XML_FIM_OK. Exit 1 se a coleta não terminou.
import { readFileSync } from 'node:fs';

const S = process.argv[2];
if (!S) { console.error('uso: bun scripts/fiscal-fase0-analisar-xml.ts <dir>'); process.exit(2); }
const bruto = readFileSync(`${S}/xml.jsonl`, 'utf8');
if (!bruto.includes('FIM_OK')) { console.error('coleta incompleta'); process.exit(1); }

type Item = { cProd: string; cfop: string; ncm: string; qCom: number | null; vProd: number | null; orig: string | null;
  cst: string | null; csosn: string | null; vICMS: number | null; vBCST: number | null; vICMSST: number | null;
  vICMSSTRet: number | null; vBCSTRet: number | null; vIPI: number | null };
type Nf = { nIdNfe: number; sem_xml?: boolean; chave: string; indFinal: string; idDest: string; uf_dest: string;
  indIEDest: string; uf_entrega: string | null; crt: string; vNF: number; vProd: number; vST: number; vIPI: number;
  vFrete: number; vDesc: number; vICMSUFDest: number | null; vIBS: number | null; vCBS: number | null; itens: Item[] };

const amostra: { ch: string; estrato: string; nIdNF: number }[] = JSON.parse(readFileSync(`${S}/amostra.json`, 'utf8'));
const estratoDe = new Map(amostra.map((a) => [a.nIdNF, a.estrato]));
const nfs: Nf[] = bruto.split('\n').filter((l) => l.startsWith('{')).map((l) => JSON.parse(l));
const vih = new Map<string, { sku: string; qtd: number; v: number; vICMS: number | null }[]>();
for (const l of readFileSync(`${S}/vih_itens.psv`, 'utf8').trim().split('\n')) {
  const [ch, sku, q, v, icms] = l.split('|');
  const a = vih.get(ch) ?? []; a.push({ sku, qtd: Number(q), v: Number(v), vICMS: icms === '' ? null : Number(icms) });
  vih.set(ch, a);
}

const conta = (m: Map<string, number>, k: string) => m.set(k, (m.get(k) ?? 0) + 1);
const imprime = (titulo: string, m: Map<string, number>) =>
  console.log(titulo, JSON.stringify(Object.fromEntries([...m.entries()].sort((a, b) => b[1] - a[1]))));

const semXml = nfs.filter((n) => n.sem_xml).length;
const ok = nfs.filter((n) => !n.sem_xml);
const doEspelho = ok.filter((n) => estratoDe.get(n.nIdNfe) !== 'faltante-maio');
const faltantes = ok.filter((n) => estratoDe.get(n.nIdNfe) === 'faltante-maio');
console.log('nfs', nfs.length, 'sem_xml', semXml, 'com_xml', ok.length, 'do_espelho', doEspelho.length, 'faltantes_maio', faltantes.length);
console.log('faltantes_maio_confirmadas_no_xml', faltantes.filter((n) => n.chave && !vih.has(n.chave)).length,
  'vNF', faltantes.reduce((s, n) => s + n.vNF, 0).toFixed(2));

// 1) Contexto fiscal da nota (só o XML tem)
const ctx = new Map<string, number>(), cst = new Map<string, number>(), cenario = new Map<string, Map<string, number>>();
const stItens = { com_vBCST: 0, com_vICMSST: 0, com_vICMSSTRet: 0, itens: 0 };
let nfComST = 0, nfComDifal = 0, nfComIBS = 0, nfEntregaDiferente = 0;
for (const n of ok) {
  conta(ctx, `idDest=${n.idDest}|indFinal=${n.indFinal}|indIEDest=${n.indIEDest}|UF=${n.uf_dest}`);
  if ((n.vST ?? 0) > 0) nfComST++;
  if ((n.vICMSUFDest ?? 0) > 0) nfComDifal++;
  if ((n.vIBS ?? 0) > 0 || (n.vCBS ?? 0) > 0) nfComIBS++;
  if (n.uf_entrega && n.uf_entrega !== n.uf_dest) nfEntregaDiferente++;
  for (const i of n.itens) {
    stItens.itens++;
    if ((i.vBCST ?? 0) > 0) stItens.com_vBCST++;
    if ((i.vICMSST ?? 0) > 0) stItens.com_vICMSST++;
    if ((i.vICMSSTRet ?? 0) > 0 || (i.vBCSTRet ?? 0) > 0) stItens.com_vICMSSTRet++;
    const trib = i.cst ?? `CSOSN${i.csosn}`;
    conta(cst, `CST=${trib}`);
    // cenário pré-registrado: NCM4 × UF destino × indIEDest × CFOP → tratamentos (CST) observados
    const chave = `${i.ncm?.slice(0, 4)}|${n.uf_dest}|IE${n.indIEDest}|${i.cfop}`;
    const m = cenario.get(chave) ?? new Map<string, number>(); conta(m, trib); cenario.set(chave, m);
  }
}
imprime('contexto_nf', ctx);
imprime('cst_itens', cst);
console.log('st', JSON.stringify(stItens), 'nf_vST>0', nfComST, 'nf_DIFAL', nfComDifal, 'nf_IBS/CBS', nfComIBS,
  'uf_entrega≠dest', nfEntregaDiferente);
const divergentes = [...cenario.entries()].filter(([, m]) => m.size > 1);
console.log('cenarios', cenario.size, 'cenarios_com_tratamento_divergente', divergentes.length);
for (const [k, m] of divergentes) console.log('  divergente', k, JSON.stringify(Object.fromEntries(m)));

// 2) Espelho × XML (só NFs do espelho)
let qtdOk = 0, qtdDif = 0, itensSemPar = 0, vProdDif = 0, icmsDifNf = 0, nfVnfNeVprod = 0;
const motivoVnf = new Map<string, number>();
for (const n of doEspelho) {
  const e = vih.get(n.chave) ?? [];
  // agrega o XML por cProd (a edge consolida SKU repetido)
  const xq = new Map<string, { q: number; v: number; icms: number; linhas: number }>();
  for (const i of n.itens) {
    const a = xq.get(i.cProd) ?? { q: 0, v: 0, icms: 0, linhas: 0 };
    a.q += i.qCom ?? 0; a.v += i.vProd ?? 0; a.icms += i.vICMS ?? 0; a.linhas++; xq.set(i.cProd, a);
  }
  for (const [cProd, a] of xq) {
    const par = e.find((x) => x.sku === cProd);
    if (!par) { itensSemPar++; continue; }
    if (Math.abs(par.qtd - a.q) < 1e-6) qtdOk++; else qtdDif++;
    if (Math.abs(par.v - a.v) > 0.05) vProdDif++;
    if (a.linhas > 1 && par.vICMS !== null && Math.abs(par.vICMS - a.icms) > 0.05) icmsDifNf++;
  }
  if (Math.abs(n.vNF - n.vProd) > 0.05) {
    nfVnfNeVprod++;
    const m: string[] = [];
    if (n.vDesc > 0) m.push('desc'); if (n.vFrete > 0) m.push('frete'); if (n.vST > 0) m.push('st'); if (n.vIPI > 0) m.push('ipi');
    conta(motivoVnf, m.join('+') || 'outro');
  }
}
console.log('espelho_x_xml qtd_igual', qtdOk, 'qtd_diferente', qtdDif, 'item_xml_sem_par', itensSemPar,
  'vProd_diferente', vProdDif, 'sku_repetido_com_vICMS_do_raw_subestimado', icmsDifNf);
console.log('nf_vNF≠vProd', nfVnfNeVprod, 'de', doEspelho.length);
imprime('motivo_vNF≠vProd', motivoVnf);
console.log('XML_FIM_OK');
