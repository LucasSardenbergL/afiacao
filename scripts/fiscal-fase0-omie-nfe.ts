// fiscal-fase0-omie-nfe.ts — sonda SÓ LEITURA do Omie para a Fase 0 da Auditoria Fiscal e de Margem
// (spec docs/superpowers/specs/2026-12-12-auditoria-fiscal-margem-design.md). Não escreve nada em lugar nenhum.
//
// Uso (no Mac; credencial em ~/.config/afiacao/omie-oben.env — a chave NUNCA é impressa):
//   bun scripts/fiscal-fase0-omie-nfe.ts listar <dd/mm/aaaa> <dd/mm/aaaa>
//       ListarNF (saída, tpNF=1) na janela, paginando ATÉ A PÁGINA VAZIA (não confia em total_de_paginas).
//       Uma linha JSON por NF: nIdNF, nNF, serie, dEmi, chave, cancelada, vNF, vProd, vST, nItens.
//   bun scripts/fiscal-fase0-omie-nfe.ts xml <nIdNF> [...]
//       ObterNfe (XML autorizado) e extrai o que o ListarNF não traz: CST/CSOSN, vICMSST/vST/vICMSSTRet,
//       UF do destinatário e de entrega, indFinal, indIEDest, vNF, finNFe, CFOP e qCom por item.
//   bun scripts/fiscal-fase0-omie-nfe.ts receb <nIdReceb> [...]
//       ConsultarRecebimento (NF de ENTRADA): por item, preço, CFOP, CST de entrada, IPI/ST, CEST e a
//       configuração `itensCustoEstoque` (o que o Omie põe no custo médio: ICMS, IPI, ST, PIS, COFINS, frete).
// Saída: JSON por linha e `FIM_OK` no fim. Exit: 0 ok · 2 uso/credencial · 1 falha da API.
import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { redigirSegredo } from '../supabase/functions/_shared/omie-falha';

const arq = join(homedir(), '.config/afiacao/omie-oben.env');
if (!existsSync(arq)) { console.error('sem credencial'); process.exit(2); }
const env = Object.fromEntries(
  readFileSync(arq, 'utf8').split('\n').filter((l) => l.includes('=')).map((l) => {
    const i = l.indexOf('=');
    return [l.slice(0, i).trim(), l.slice(i + 1).trim().replace(/^["']|["']$/g, '')];
  }),
);
const app_key = env.OMIE_OBEN_APP_KEY;
const app_secret = env.OMIE_OBEN_APP_SECRET;
if (!app_key || !app_secret) { console.error('credencial ilegível'); process.exit(2); }

const espera = (ms: number) => new Promise((r) => setTimeout(r, ms));
type Json = Record<string, unknown>;
const obj = (v: unknown): Json => (v && typeof v === 'object' ? v as Json : {});
const num = (v: unknown): number | null => {
  if (v === null || v === undefined || v === '') return null; // ausente ≠ zero
  const n = Number(String(v).replace(',', '.'));
  return Number.isFinite(n) ? n : null;
};

async function omie(url: string, call: string, param: Json): Promise<Json> {
  for (let tentativa = 1; tentativa <= 4; tentativa++) {
    let r: Response;
    try {
      r = await fetch(url, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ call, app_key, app_secret, param: [param] }),
        signal: AbortSignal.timeout(90_000),
      });
    } catch (e) {
      // Socket mudo / rede: tenta de novo; na última, a falha sobe (nunca vira "página vazia").
      if (tentativa < 4) { await espera(5_000 * tentativa); continue; }
      throw e;
    }
    const j = obj(await r.json().catch(() => ({})));
    const fault = String(j.faultstring ?? '');
    // Limite de consumo / redundância: espera e tenta de novo; o resto é falha real.
    if (/consumo|redundante|bloquead|Too many|SOAP-ENV:Server/i.test(fault) && tentativa < 4) {
      // A Omie diz quanto esperar ("Aguarde 21 segundos"); retentar antes disso reinicia a contagem.
      const s = Number((fault.match(/Aguarde (\d+) segundo/i) ?? [])[1] ?? 0);
      await espera(Math.max(5_000 * tentativa, (s + 2) * 1_000));
      continue;
    }
    if (!r.ok || fault) throw new Error(`${call} HTTP ${r.status}: ${fault || 'sem corpo'}`);
    return j;
  }
  throw new Error(`${call}: esgotou as tentativas`);
}

/** Valor da 1ª ocorrência de <tag>…</tag> dentro de `xml` (null se ausente). */
function tag(xml: string, nome: string): string | null {
  const m = xml.match(new RegExp(`<${nome}>([^<]*)</${nome}>`));
  return m ? m[1] : null;
}
function blocos(xml: string, nome: string): string[] {
  return [...xml.matchAll(new RegExp(`<${nome}[ >][\\s\\S]*?</${nome}>`, 'g'))].map((m) => m[0]);
}

async function listar(ini: string, fim: string) {
  for (let pagina = 1; pagina <= 2000; pagina++) {
    let j: Json;
    try {
      j = await omie('https://app.omie.com.br/api/v1/produtos/nfconsultar/', 'ListarNF', {
        pagina, registros_por_pagina: 50, apenas_importado_api: 'N', dEmiInicial: ini, dEmiFinal: fim,
        tpNF: '1', filtrar_por_status: 'N', ordenar_por: 'CODIGO',
      });
    } catch (e) {
      // Página além do fim: a Omie responde fault de "não existem registros" — é o fim, não falha.
      if (/Não existem registros/i.test(String(e))) break;
      throw e;
    }
    const nfs = (j.nfCadastro as unknown[] | undefined) ?? [];
    if (nfs.length === 0) break;
    for (const n of nfs.map(obj)) {
      const ide = obj(n.ide); const compl = obj(n.compl); const tot = obj(obj(n.total).ICMSTot);
      console.log(JSON.stringify({
        nIdNF: num(compl.nIdNF), nNF: num(ide.nNF), serie: ide.serie ?? null, dEmi: ide.dEmi ?? null,
        chave: compl.cChaveNFe ?? null, cancelada: ide.dCan ?? obj(n.info).cancelada ?? null,
        finNFe: ide.finNFe ?? null, vNF: num(tot.vNF), vProd: num(tot.vProd), vST: num(tot.vST),
        nItens: Array.isArray(n.det) ? n.det.length : null,
      }));
    }
    await espera(400);
  }
}

async function xml(ids: number[]) {
  for (const nIdNfe of ids) {
    const j = await omie('https://app.omie.com.br/api/v1/produtos/dfedocs/', 'ObterNfe', { nIdNfe });
    // A Omie devolve o XML HTML-escapado (&lt; &quot; …) — medido 2026-12-12; decodifica (&amp; por último).
    const x = String(j.cXmlNfe ?? '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"')
      .replace(/&apos;/g, "'").replace(/&amp;/g, '&');
    if (!x.includes('<infNFe')) {
      // Medido 2026-12-12: "Não é possível emitir DANFE para documento de inutilização" (cCodStatus 1015) —
      // número inutilizado que o ListarNF lista como NF válida. É dado da amostra, não falha da leitura.
      console.log(JSON.stringify({ nIdNfe, sem_xml: true, status: j.cCodStatus ?? null, motivo: j.cDesStatus ?? null }));
      continue;
    }
    const dest = blocos(x, 'dest')[0] ?? '';
    const entrega = blocos(x, 'entrega')[0] ?? '';
    const tot = blocos(x, 'ICMSTot')[0] ?? '';
    const itens = blocos(x, 'det').map((d) => {
      const icms = blocos(d, 'ICMS')[0] ?? '';
      return {
        cProd: tag(d, 'cProd'), cfop: tag(d, 'CFOP'), ncm: tag(d, 'NCM'), qCom: num(tag(d, 'qCom')),
        uCom: tag(d, 'uCom'), vProd: num(tag(d, 'vProd')), orig: tag(icms, 'orig'),
        cst: tag(icms, 'CST'), csosn: tag(icms, 'CSOSN'), vICMS: num(tag(icms, 'vICMS')),
        vBCST: num(tag(icms, 'vBCST')), vICMSST: num(tag(icms, 'vICMSST')),
        vICMSSTRet: num(tag(icms, 'vICMSSTRet')), vBCSTRet: num(tag(icms, 'vBCSTRet')),
        vICMSSubstituto: num(tag(icms, 'vICMSSubstituto')),
        vIPI: num(tag(blocos(d, 'IPI')[0] ?? '', 'vIPI')),
      };
    });
    console.log(JSON.stringify({
      nIdNfe, chave: (x.match(/Id="NFe(\d{44})"/) ?? [])[1] ?? null, nNF: tag(x, 'nNF'), serie: tag(x, 'serie'),
      dhEmi: tag(x, 'dhEmi'), natOp: tag(x, 'natOp'), finNFe: tag(x, 'finNFe'), tpNF: tag(x, 'tpNF'),
      indFinal: tag(x, 'indFinal'), indPres: tag(x, 'indPres'), idDest: tag(x, 'idDest'),
      uf_emit: tag(blocos(x, 'enderEmit')[0] ?? '', 'UF'), crt: tag(x, 'CRT'),
      uf_dest: tag(dest, 'UF'), indIEDest: tag(dest, 'indIEDest'), dest_tem_ie: tag(dest, 'IE') !== null,
      dest_pj: tag(dest, 'CNPJ') !== null, uf_entrega: entrega ? tag(entrega, 'UF') : null,
      vNF: num(tag(tot, 'vNF')), vProd: num(tag(tot, 'vProd')), vST: num(tag(tot, 'vST')),
      vICMS: num(tag(tot, 'vICMS')), vIPI: num(tag(tot, 'vIPI')), vFrete: num(tag(tot, 'vFrete')),
      vDesc: num(tag(tot, 'vDesc')), vICMSUFDest: num(tag(tot, 'vICMSUFDest')), vFCPST: num(tag(tot, 'vFCPST')),
      vIBS: num(tag(x, 'vIBS')), vCBS: num(tag(x, 'vCBS')), itens,
    }));
    await espera(400);
  }
}

async function receb(ids: number[]) {
  for (const nIdReceb of ids) {
    let j: Json;
    try {
      j = await omie('https://app.omie.com.br/api/v1/produtos/recebimentonfe/', 'ConsultarRecebimento', { nIdReceb });
    } catch (e) {
      // Recebimento apagado no Omie (o espelho ainda tem o id): registra e segue — dado, não falha da leitura.
      if (/encontrar os dados do Recebimento/i.test(String(e))) { console.log(JSON.stringify({ nIdReceb, nao_encontrado: true })); continue; }
      throw e;
    }
    const cab = obj(j.cabec);
    for (const it of ((j.itensRecebimento as unknown[] | undefined) ?? []).map(obj)) {
      const c = obj(it.itensCabec); const aj = obj(it.itensAjustes); const st = obj(aj.itensSitTribEnt);
      const stEnt = obj(st.itensSitTribICMSSTEnt);
      console.log(JSON.stringify({
        nIdReceb, dEmi: cab.dEmissaoNFe ?? null, cfop_nf: c.cCFOP ?? null, cfop_entrada: aj.cCFOPEntrada ?? null,
        gera_estoque: aj.cNaoGerarMovEstoque === 'N', cProd: c.cCodigoProduto ?? null, ncm: c.cNCM ?? null,
        qtd: num(c.nQtdeNFe), qtd_estoque: num(aj.nQtdeRecebida), unid_estoque: aj.cUnidade ?? null, preco: num(c.nPrecoUnit), vTotalItem: num(c.vTotalItem), vDesconto: num(c.vDesconto),
        cst_icms_ent: st.cSitTribICMSE ?? null, nao_credita_icms: st.cNaoCredICMSE ?? null,
        cst_ipi_ent: st.cSitTribIPIE ?? null, st_ent: num(stEnt.nValorST), cest: obj(it.itensICMSST).cCEST ?? null,
        icms: obj(it.itensICMS), ipi: obj(it.itensIPI), custo: obj(it.itensCustoEstoque),
      }));
    }
    await espera(400);
  }
}

try {
  const [modo, ...args] = process.argv.slice(2);
  if (modo === 'listar' && args.length === 2 && args.every((a) => /^\d{2}\/\d{2}\/\d{4}$/.test(a))) {
    await listar(args[0], args[1]);
  } else if (modo === 'receb' && args.length > 0 && args.every((a) => /^\d+$/.test(a))) {
    await receb(args.map(Number));
  } else if (modo === 'xml' && args.length > 0 && args.every((a) => /^\d+$/.test(a))) {
    await xml(args.map(Number));
  } else {
    console.error('uso: listar <dd/mm/aaaa> <dd/mm/aaaa> | xml <nIdNF> [...] | receb <nIdReceb> [...]');
    process.exit(2);
  }
  console.log('FIM_OK');
} catch (e) {
  console.error(redigirSegredo(String(e)));
  process.exit(1);
}
