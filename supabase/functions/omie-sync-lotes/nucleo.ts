// Núcleo puro da edge `omie-sync-lotes` (K5 opção A): lê as páginas do `ListarLotes`
// (`produtos/produtoslote`) e monta o snapshot que a função `omie_lote_snapshot_substituir` grava.
//
// Contrato medido (spec 2026-12-13-picking-f1-contrato-lote-omie.md §2, e re-medido em 2026-12-14):
//   - página com dados: HTTP 200, `cCodStatus "0"`, `listaLotes` = array de `{ ident, lotes[] }`;
//   - fim da listagem: HTTP 200, `cCodStatus "1010"` ("Não existem registros para a página [n]"),
//     `listaLotes` não-array e os totais zerados. Na Colacor isso vem JÁ na página 1 = zero lotes, que
//     é resposta VÁLIDA, não erro;
//   - `nTotPaginas` não decide nada: a listagem só fecha na página 1010 (regra do Omie no repo).
//
// Regras:
//   - Precisão > recall. Qualquer coisa fora do contrato (status desconhecido, chave do lote ilegível,
//     produto ou lote repetido, total declarado ≠ total lido) LANÇA: a edge não grava, e o snapshot
//     anterior da empresa fica intacto.
//   - Ausente ≠ zero: número/data/texto que não veio, veio vazio ou veio ilegível vira `null`, nunca 0.

/** Teto anti-runaway: hoje é 1 página (60 produtos na Oben, 500/página). 50 páginas = 25 mil produtos. */
export const MAX_PAGINAS_LOTES = 50;
export const REGISTROS_POR_PAGINA = 500;

export type ProdutoSnapshot = {
  n_cod_prod: number;
  c_cod_int_prod: string | null;
  c_cod_produto: string | null;
};

export type LoteSnapshot = {
  n_id_lote: number;
  n_id_local: number;
  n_cod_prod: number;
  c_num_lote: string | null;
  d_fabricacao: string | null;
  d_validade: string | null;
  n_quant_entrada: number | null;
  n_quant_saida: number | null;
  n_saldo_lote: number | null;
  n_quant_reservada: number | null;
  n_quant_disponivel: number | null;
  c_cod_agregacao: string | null;
  c_obs: string | null;
};

export type ItemListaLotes = { ident?: unknown; lotes?: unknown };

export type VeredictoPagina =
  | { tipo: "dados"; itens: ItemListaLotes[]; totalDeclarado: number | null }
  | { tipo: "fim" };

/** Erro de contrato: a listagem NÃO pode virar snapshot. */
export class ListagemLotesInvalida extends Error {
  constructor(mensagem: string) {
    super(mensagem);
    this.name = "ListagemLotesInvalida";
  }
}

function ehObjeto(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

/** Decide o que uma resposta (já HTTP 2xx e sem `faultstring`) do `ListarLotes` significa. */
export function classificarPagina(resposta: unknown, pagina: number): VeredictoPagina {
  if (!ehObjeto(resposta)) {
    throw new ListagemLotesInvalida(`página ${pagina}: resposta não é objeto`);
  }
  const status = typeof resposta.cCodStatus === "string" ? resposta.cCodStatus.trim() : null;
  const lista = resposta.listaLotes;
  // Uma página de fim que DECLARA registros é contraditória: aceitá-la trocaria um snapshot bom por um vazio
  // (Codex, rodada 1). O 1010 real vem com os totais zerados.
  const declaradoNoFim = inteiroPositivo(resposta.nTotRegistros);
  if (status === "1010") {
    if (Array.isArray(lista) && lista.length > 0) {
      throw new ListagemLotesInvalida(`página ${pagina}: status 1010 com ${lista.length} itens`);
    }
    if (declaradoNoFim !== null) {
      throw new ListagemLotesInvalida(`página ${pagina}: status 1010 declarando ${declaradoNoFim} registros`);
    }
    return { tipo: "fim" };
  }
  if (status !== "0") {
    throw new ListagemLotesInvalida(`página ${pagina}: cCodStatus fora do contrato (${String(resposta.cCodStatus)})`);
  }
  if (!Array.isArray(lista)) {
    throw new ListagemLotesInvalida(`página ${pagina}: status 0 sem listaLotes`);
  }
  // Status 0 com lista vazia é "página vazia" — o fim, como na regra geral do Omie — desde que não declare
  // registros que ela mesma não trouxe na página 1.
  if (lista.length === 0) {
    if (pagina === 1 && declaradoNoFim !== null) {
      throw new ListagemLotesInvalida(`página 1: lista vazia declarando ${declaradoNoFim} registros`);
    }
    return { tipo: "fim" };
  }
  return { tipo: "dados", itens: lista as ItemListaLotes[], totalDeclarado: declaradoNoFim };
}

function inteiroPositivo(v: unknown): number | null {
  const n = typeof v === "number" ? v : typeof v === "string" && /^\d+$/.test(v.trim()) ? Number(v.trim()) : NaN;
  return Number.isSafeInteger(n) && n > 0 ? n : null;
}

/** Decimal do Omie → número; ausente, vazio ou ilegível ⇒ null (nunca 0). */
export function numeroOuNull(v: unknown): number | null {
  if (typeof v === "number") return Number.isFinite(v) ? v : null;
  if (typeof v === "string") {
    const t = v.trim();
    if (!/^-?\d+(\.\d+)?$/.test(t)) return null;
    const n = Number(t);
    return Number.isFinite(n) ? n : null;
  }
  return null;
}

/** Texto aparado; vazio ou não-texto ⇒ null ("não informado"). */
export function textoOuNull(v: unknown): string | null {
  if (typeof v !== "string") return null;
  const t = v.trim();
  return t === "" ? null : t;
}

/** `dd/mm/aaaa` → `aaaa-mm-dd`, só se for uma data de calendário real; senão null. */
export function dataOuNull(v: unknown): string | null {
  if (typeof v !== "string") return null;
  const m = /^(\d{2})\/(\d{2})\/(\d{4})$/.exec(v.trim());
  if (!m) return null;
  const [, dd, mm, aaaa] = m;
  const d = new Date(Date.UTC(Number(aaaa), Number(mm) - 1, Number(dd)));
  if (d.getUTCFullYear() !== Number(aaaa) || d.getUTCMonth() !== Number(mm) - 1 || d.getUTCDate() !== Number(dd)) {
    return null;
  }
  return `${aaaa}-${mm}-${dd}`;
}

function chave(v: unknown, campo: string, onde: string): number {
  const n = inteiroPositivo(v);
  if (n === null) throw new ListagemLotesInvalida(`${onde}: ${campo} ilegível (${JSON.stringify(v)})`);
  return n;
}

export type Snapshot = {
  produtos: ProdutoSnapshot[];
  lotes: LoteSnapshot[];
  paginas: number;
  datasIlegiveis: number;
};

/**
 * Acumula as páginas `dados` de uma listagem que JÁ fechou (a última foi `fim`) e devolve o snapshot.
 * `paginasLidas` conta as páginas com dados + a página de fim.
 */
export function montarSnapshot(paginasDados: Array<{ itens: ItemListaLotes[]; totalDeclarado: number | null }>, paginasLidas: number): Snapshot {
  const produtos = new Map<number, ProdutoSnapshot>();
  const lotes = new Map<string, LoteSnapshot>();
  let datasIlegiveis = 0;
  let totalDeclarado: number | null = null;

  paginasDados.forEach((pg, i) => {
    if (pg.totalDeclarado !== null) totalDeclarado = Math.max(totalDeclarado ?? 0, pg.totalDeclarado);
    pg.itens.forEach((item, j) => {
      const onde = `página ${i + 1}, item ${j + 1}`;
      if (!ehObjeto(item) || !ehObjeto(item.ident)) throw new ListagemLotesInvalida(`${onde}: sem ident`);
      const ident = item.ident;
      const nCodProd = chave(ident.nCodProd, "nCodProd", onde);
      if (produtos.has(nCodProd)) throw new ListagemLotesInvalida(`${onde}: produto ${nCodProd} repetido na listagem`);
      produtos.set(nCodProd, {
        n_cod_prod: nCodProd,
        c_cod_int_prod: textoOuNull(ident.cCodIntProd),
        c_cod_produto: textoOuNull(ident.cCodProduto),
      });
      // `lotes` ausente NÃO é "sem lote": o produto sem lote vem com `lotes: []` (medido). Tratar a omissão como
      // vazio apagaria o saldo do produto passando pela conferência de total (Codex, rodada 1).
      const lista = item.lotes;
      if (!Array.isArray(lista)) throw new ListagemLotesInvalida(`${onde}: lotes ausente ou não é array`);
      lista.forEach((l, k) => {
        const ondeLote = `${onde}, lote ${k + 1}`;
        if (!ehObjeto(l)) throw new ListagemLotesInvalida(`${ondeLote}: não é objeto`);
        const nIdLote = chave(l.nIdLote, "nIdLote", ondeLote);
        const nIdLocal = chave(l.nIdLocal, "nIdLocal", ondeLote);
        const k2 = `${nIdLote}:${nIdLocal}`;
        if (lotes.has(k2)) throw new ListagemLotesInvalida(`${ondeLote}: lote ${nIdLote} no local ${nIdLocal} repetido`);
        const fab = dataOuNull(l.dDataFabricacao);
        const val = dataOuNull(l.dDataValidade);
        if (fab === null && textoOuNull(l.dDataFabricacao) !== null) datasIlegiveis++;
        if (val === null && textoOuNull(l.dDataValidade) !== null) datasIlegiveis++;
        lotes.set(k2, {
          n_id_lote: nIdLote,
          n_id_local: nIdLocal,
          n_cod_prod: nCodProd,
          c_num_lote: textoOuNull(l.cNumLote),
          d_fabricacao: fab,
          d_validade: val,
          n_quant_entrada: numeroOuNull(l.nQuantEntrada),
          n_quant_saida: numeroOuNull(l.nQuantSaida),
          n_saldo_lote: numeroOuNull(l.nSaldoLote),
          n_quant_reservada: numeroOuNull(l.nQuantReservada),
          n_quant_disponivel: numeroOuNull(l.nQuantDisponivel),
          c_cod_agregacao: textoOuNull(l.cCodAgregacao),
          c_obs: textoOuNull(l.cObs),
        });
      });
    });
  });

  // O total declarado conta PRODUTOS (medido: nTotRegistros 60 = 60 itens de listaLotes). Se o Omie
  // declarou um total, a leitura tem de bater: página que "andou" no meio da listagem perde ou repete
  // produto sem nenhum outro sinal.
  if (totalDeclarado !== null && totalDeclarado !== produtos.size) {
    throw new ListagemLotesInvalida(`total declarado ${totalDeclarado} ≠ ${produtos.size} produtos lidos`);
  }
  return { produtos: [...produtos.values()], lotes: [...lotes.values()], paginas: paginasLidas, datasIlegiveis };
}

export type ContaPedida = "vendas" | "colacor_vendas";
const CONTAS_VALIDAS: readonly ContaPedida[] = ["vendas", "colacor_vendas"];

/**
 * Quais empresas o corpo pede. Só o corpo SEM `accounts` cai no padrão das duas: `accounts` presente e fora
 * do contrato (não-array, vazio, conta desconhecida) é recusa — um `{"accounts":"vendas"}` manual não pode
 * virar troca do snapshot das DUAS empresas (Codex, rodada 1).
 */
export function decidirContas(corpo: unknown): { ok: true; contas: ContaPedida[] } | { ok: false; erro: string } {
  if (!ehObjeto(corpo)) return { ok: false, erro: "corpo precisa ser um objeto JSON" };
  if (!("accounts" in corpo) || corpo.accounts === undefined) return { ok: true, contas: [...CONTAS_VALIDAS] };
  const a = corpo.accounts;
  if (!Array.isArray(a) || a.length === 0) return { ok: false, erro: "accounts precisa ser lista não vazia" };
  const invalidas = a.filter((x) => !CONTAS_VALIDAS.includes(x as ContaPedida));
  if (invalidas.length > 0) return { ok: false, erro: `accounts fora do contrato: ${JSON.stringify(invalidas)}` };
  return { ok: true, contas: [...new Set(a as ContaPedida[])] };
}

/**
 * A RPC falhou. Se o erro veio do Postgres (tem `code`), a troca NÃO aconteceu (a transação desfez). Sem
 * `code` o desfecho é desconhecido (a conexão pode ter caído DEPOIS do commit): reconcilia pelo cabeçalho —
 * se ele carrega o nosso `capturado_em`, a troca aconteceu (Codex, rodada 1).
 */
export function desfechoRpc(
  erro: { code?: string | null },
  capturadoEmNoBanco: string | null | undefined,
  nossoCapturadoEm: string,
): "gravado" | "nao_gravado" | "indeterminado" {
  if (capturadoEmNoBanco && Date.parse(capturadoEmNoBanco) === Date.parse(nossoCapturadoEm)) return "gravado";
  if (erro.code) return "nao_gravado";
  return "indeterminado";
}
