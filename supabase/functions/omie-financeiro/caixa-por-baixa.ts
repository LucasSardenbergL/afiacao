// DRE CAIXA por BAIXA (v1.25): a parte já recebida/paga do 'PAGTO PARCIAL' entra no mês em que
// entrou no caixa, e a liquidação posterior entra só pelo RESTANTE.
//
// Até a v1.24 o caixa era por TÍTULO: uma data (baixa derivada de `v_titulo_baixas`, senão
// vencimento) e um valor (documento). 'PAGTO PARCIAL' ficava FORA do filtro de status, então o
// que o cliente já tinha pago nunca entrava; quando o título liquidava, o documento INTEIRO caía no
// mês da última baixa. Medido em prod (psql-ro, 2026-12-01): oben receita de dez/2026 −8,6% só
// com 2 títulos liquidados em 01/12 que já tinham 63% e 39% recebidos em meses anteriores.
//
// Fonte da data e do valor de cada baixa: a linha BANCÁRIA (`CONTA_CORRENTE_REC`/`_PAG`) com
// `omie_ncodbaixa` em `fin_movimentacoes` — a identidade da baixa desde 2026-11-27 (CHECK
// `fin_movimentacoes_chave_baixa` + UNIQUE ⇒ uma linha por baixa). É a mesma ótica do DFC
// realizado. Linhas da ótica do título (`CONTA_A_*`) são VERSÕES (hash), não baixas — delas só
// sai o líquido vigente, para a mesma trava do DFC (`pendente_conciliacao`).
//
// Regras (puras em `planejarCaixaTitulo`; tudo em centavos inteiros):
//   PAGTO PARCIAL → por baixa SE o pago atestado pelo sync (v1.24) existe E a soma das baixas
//     casa com ele (±2 centavos). Senão FORA (como até aqui), contado por motivo — nunca
//     vencimento, emissão ou hoje (ausente ≠ zero).
//   Liquidado (RECEBIDO/PAGO/LIQUIDADO) com ≥ 2 baixas → por baixa SE soma ≤ líquido vigente +
//     1 centavo (trava do DFC: baixa fantasma/cancelada que ficou no espelho) E as baixas dos
//     meses ANTERIORES ao da última não cobrem o documento. Meses anteriores recebem a soma das
//     suas baixas; o mês da última recebe documento − anteriores (total = documento, a mesma
//     semântica "face" de `valorCaixaEfetivo`). É isso que impede a dupla contagem: a dedução
//     depende das DATAS das baixas, não do que um snapshot antigo gravou. ≥ 2 baixas (e não
//     "≥ 2 meses") porque todo ex-parcial tem ≥ 2 baixas: a data bancária do parcial nunca se
//     mistura com a data da ótica do título no MESMO título.
//   Qualquer outro caso → comportamento de antes (`modo: "titulo"`), com o motivo contado quando
//     é degradação.
//
// Leitura (`carregarCaixaPorBaixa`): erro LANÇA (mapa vazio fabricado contaria o título no mês
// errado), keyset + teto via `paginarComTeto`, `in` em lotes.

import { type BancoTitulos, paginarComTeto, type TabelaTitulos } from "./titulos-dre.ts";

export const CONTRATO_CAIXA_POR_BAIXA = "caixa-por-baixa-v1";
export const STATUS_PARCIAL = "PAGTO PARCIAL";
const STATUS_LIQUIDADO = new Set(["RECEBIDO", "PAGO", "LIQUIDADO"]);
/** Casamento soma das baixas × pago atestado. */
export const TOLERANCIA_CASA_CENTAVOS = 2;
/** Trava do DFC: soma > líquido vigente + 0,01 ⇒ não conciliado. */
export const TOLERANCIA_LIQUIDO_CENTAVOS = 1;
/** Valores por requisição no `in` (URL do PostgREST). */
export const LOTE_CODIGOS = 150;

export type BaixaCC = { data: string; centavos: number };

export type MotivoFora = "pago_nao_atestado" | "sem_baixa_datada" | "baixa_nao_casa";
export type MotivoTitulo =
  | "documento_ausente"
  | "liquido_ausente"
  | "baixas_excedem_liquido"
  | "anteriores_cobrem_documento";

export type PlanoCaixa =
  | { modo: "por_baixa"; porMes: Map<string, number> } // "YYYY-MM" → centavos
  | { modo: "fora"; motivo: MotivoFora }
  | { modo: "titulo"; motivo: MotivoTitulo | null };

export function paraCentavos(v: unknown): number | null {
  if (v == null) return null;
  const n = Number(v);
  if (!Number.isFinite(n)) return null;
  return Math.round(n * 100);
}

function somarPorMes(baixas: readonly BaixaCC[]): Map<string, number> {
  const porMes = new Map<string, number>();
  for (const b of baixas) {
    const mes = b.data.slice(0, 7);
    porMes.set(mes, (porMes.get(mes) ?? 0) + b.centavos);
  }
  return porMes;
}

export function planejarCaixaTitulo(
  t: {
    status: string;
    documentoCentavos: number | null;
    pagoAtestadoCentavos: number | null;
    liquidoVigenteCentavos: number | null;
  },
  baixas: readonly BaixaCC[],
): PlanoCaixa {
  const soma = baixas.reduce((s, b) => s + b.centavos, 0);

  if (t.status === STATUS_PARCIAL) {
    if (t.pagoAtestadoCentavos == null) return { modo: "fora", motivo: "pago_nao_atestado" };
    if (baixas.length === 0) return { modo: "fora", motivo: "sem_baixa_datada" };
    if (Math.abs(soma - t.pagoAtestadoCentavos) > TOLERANCIA_CASA_CENTAVOS) {
      return { modo: "fora", motivo: "baixa_nao_casa" };
    }
    return { modo: "por_baixa", porMes: somarPorMes(baixas) };
  }

  if (!STATUS_LIQUIDADO.has(t.status) || baixas.length < 2) return { modo: "titulo", motivo: null };
  if (t.documentoCentavos == null) return { modo: "titulo", motivo: "documento_ausente" };
  if (t.liquidoVigenteCentavos == null) return { modo: "titulo", motivo: "liquido_ausente" };
  if (soma > t.liquidoVigenteCentavos + TOLERANCIA_LIQUIDO_CENTAVOS) {
    return { modo: "titulo", motivo: "baixas_excedem_liquido" };
  }
  const porMes = somarPorMes(baixas);
  const meses = [...porMes.keys()].sort();
  const ultimo = meses[meses.length - 1];
  let anteriores = 0;
  for (const m of meses) if (m !== ultimo) anteriores += porMes.get(m)!;
  const restante = t.documentoCentavos - anteriores;
  if (restante < TOLERANCIA_LIQUIDO_CENTAVOS) return { modo: "titulo", motivo: "anteriores_cobrem_documento" };
  porMes.set(ultimo, restante);
  return { modo: "por_baixa", porMes };
}

export type DecisaoCaixa =
  | { acao: "pular"; motivoFora: MotivoFora | null }
  | { acao: "por_baixa"; centavos: number }
  | { acao: "titulo"; motivo: MotivoTitulo | null };

/**
 * O que o `calcularDRE` (caixa) faz com UM título no mês `mesChave` ("YYYY-MM"). `titulo` = caminho
 * de antes (baixa derivada/vencimento, documento). PAGTO PARCIAL NUNCA vai por `titulo` — sem plano
 * (não deveria acontecer: a leitura planeja todo título que traz) é pulado, nunca datado pelo venc.
 */
export function decidirCaixaDoTitulo(plano: PlanoCaixa | undefined, status: unknown, mesChave: string): DecisaoCaixa {
  if (plano?.modo === "fora") return { acao: "pular", motivoFora: plano.motivo };
  if (plano?.modo === "por_baixa") {
    const c = plano.porMes.get(mesChave) ?? 0;
    return c === 0 ? { acao: "pular", motivoFora: null } : { acao: "por_baixa", centavos: c };
  }
  if (status === STATUS_PARCIAL) return { acao: "pular", motivoFora: null };
  return { acao: "titulo", motivo: plano?.motivo ?? null };
}

// ═══════════════ Leitura ═══════════════

type Linha = Record<string, unknown>;

const LADO = {
  CR: { tabela: "fin_contas_receber" as TabelaTitulos, cc: "CONTA_CORRENTE_REC", otica: "CONTA_A_RECEBER", tipo: "E", pago: "valor_recebido" },
  CP: { tabela: "fin_contas_pagar" as TabelaTitulos, cc: "CONTA_CORRENTE_PAG", otica: "CONTA_A_PAGAR", tipo: "S", pago: "valor_pago" },
} as const;

export class LeituraCaixaPorBaixaMalformada extends Error {
  constructor(detalhe: string) {
    super(`Leitura de baixas por título malformada: ${detalhe} — DRE caixa não é gravado.`);
    this.name = "LeituraCaixaPorBaixaMalformada";
  }
}

function codigoSeguro(v: unknown, onde: string): number {
  const n = typeof v === "string" ? Number(v) : v;
  if (typeof n !== "number" || !Number.isSafeInteger(n) || n <= 0) {
    throw new LeituraCaixaPorBaixaMalformada(`código inválido em ${onde}`);
  }
  return n;
}

function lotes<T>(xs: readonly T[], n: number): T[][] {
  const out: T[][] = [];
  for (let i = 0; i < xs.length; i += n) out.push(xs.slice(i, i + n));
  return out;
}

export type CaixaPorBaixaCarregado = {
  /** Títulos que a leitura por status/data NÃO trouxe, mas que têm baixa no mês ou são PAGTO PARCIAL. */
  titulosExtras: Linha[];
  /** Plano por código, para TODO título do universo (os do mês + os extras). */
  planos: Map<number, PlanoCaixa>;
};

/**
 * `titulosDoMes`: o que a leitura de antes já trouxe (status ST, venc/baixa no mês). `select` é o
 * MESMO select desses títulos e precisa ter `status_titulo` e a coluna do pago.
 */
export async function carregarCaixaPorBaixa(
  db: BancoTitulos,
  p: {
    lado: "CR" | "CP";
    company: string;
    inicioMes: string;
    fimMes: string;
    select: string;
    statuses: readonly string[];
    titulosDoMes: readonly Linha[];
  },
): Promise<CaixaPorBaixaCarregado> {
  const L = LADO[p.lado];
  const rotulo = `caixa-por-baixa ${p.lado} ${p.company} ${p.inicioMes}`;

  // 1. Baixas bancárias DATADAS no mês → códigos de título.
  const doMes = await paginarComTeto(
    db, "fin_movimentacoes", "omie_codigo_lancamento",
    (q) =>
      q.eq("company", p.company).eq("categoria_descricao", L.cc).eq("tipo", L.tipo)
        .gt("omie_ncodbaixa", 0).gt("valor", 0)
        .gte("data_movimento", p.inicioMes).lt("data_movimento", p.fimMes),
    `${rotulo} baixas-do-mes`,
  );
  // 2. Todo PAGTO PARCIAL da empresa (dezenas): a parte paga pode ter data em qualquer mês.
  const parciais = await paginarComTeto(
    db, L.tabela, p.select,
    (q) => q.eq("company", p.company).eq("status_titulo", STATUS_PARCIAL),
    `${rotulo} parciais`,
  );

  const conhecidos = new Map<number, Linha>();
  for (const t of p.titulosDoMes) {
    if (t.omie_codigo_lancamento == null) continue;
    conhecidos.set(codigoSeguro(t.omie_codigo_lancamento, "título do mês"), t);
  }
  const titulosExtras: Linha[] = [];
  for (const t of parciais) {
    const c = codigoSeguro(t.omie_codigo_lancamento, "PAGTO PARCIAL");
    if (!conhecidos.has(c)) { conhecidos.set(c, t); titulosExtras.push(t); }
  }
  const faltam = new Set<number>();
  for (const b of doMes) {
    if (b.omie_codigo_lancamento == null) continue; // baixa sem título: não é título da DRE
    const c = codigoSeguro(b.omie_codigo_lancamento, "baixa do mês");
    if (!conhecidos.has(c)) faltam.add(c);
  }
  // 3. Títulos das baixas do mês que a leitura por status/data não trouxe.
  const statusesUniverso = [...new Set([...p.statuses, STATUS_PARCIAL])];
  for (const lote of lotes([...faltam], LOTE_CODIGOS)) {
    const linhas = await paginarComTeto(
      db, L.tabela, p.select,
      (q) => q.eq("company", p.company).in("status_titulo", statusesUniverso).in("omie_codigo_lancamento", lote),
      `${rotulo} titulos-extras`,
    );
    for (const t of linhas) {
      const c = codigoSeguro(t.omie_codigo_lancamento, "título extra");
      if (!conhecidos.has(c)) { conhecidos.set(c, t); titulosExtras.push(t); }
    }
  }

  // 4. Todas as baixas (qualquer data) de todo o universo.
  const codigos = [...conhecidos.keys()];
  const baixas = new Map<number, BaixaCC[]>();
  const vistos = new Set<number>();
  for (const lote of lotes(codigos, LOTE_CODIGOS)) {
    const linhas = await paginarComTeto(
      db, "fin_movimentacoes", "omie_codigo_lancamento, omie_ncodbaixa, data_movimento, valor, ausente_omie_desde",
      (q) =>
        q.eq("company", p.company).eq("categoria_descricao", L.cc).eq("tipo", L.tipo)
          .gt("omie_ncodbaixa", 0).gt("valor", 0).in("omie_codigo_lancamento", lote),
      `${rotulo} baixas`,
    );
    for (const l of linhas) {
      const nb = codigoSeguro(l.omie_ncodbaixa, "nCodBaixa");
      // A UNIQUE + CHECK garantem uma linha por nCodBaixa; repetida = leitura duplicada (página).
      if (vistos.has(nb)) throw new LeituraCaixaPorBaixaMalformada(`nCodBaixa repetido`);
      vistos.add(nb);
      if (l.ausente_omie_desde != null) continue; // sumiu do Omie: não é caixa observado
      const data = l.data_movimento;
      const cent = paraCentavos(l.valor);
      if (typeof data !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(data) || cent == null || cent <= 0) {
        throw new LeituraCaixaPorBaixaMalformada(`baixa sem data/valor`);
      }
      const c = codigoSeguro(l.omie_codigo_lancamento, "baixa");
      const arr = baixas.get(c) ?? [];
      arr.push({ data, centavos: cent });
      baixas.set(c, arr);
    }
  }

  // 5. Líquido vigente (ótica do título, última RELIDA) — só para liquidados com ≥ 2 baixas.
  const precisamLiquido = codigos.filter((c) =>
    (baixas.get(c)?.length ?? 0) >= 2 && STATUS_LIQUIDADO.has(String(conhecidos.get(c)!.status_titulo))
  );
  const liquido = new Map<number, { lido: string; cent: number | null }>();
  for (const lote of lotes(precisamLiquido, LOTE_CODIGOS)) {
    const linhas = await paginarComTeto(
      db, "fin_movimentacoes", "omie_codigo_lancamento, resumo_val_liquido, resumo_lido_em",
      (q) =>
        q.eq("company", p.company).eq("categoria_descricao", L.otica).eq("tipo", L.tipo)
          .gt("resumo_lido_em", "1900-01-01").in("omie_codigo_lancamento", lote),
      `${rotulo} liquido-vigente`,
    );
    for (const l of linhas) {
      const c = codigoSeguro(l.omie_codigo_lancamento, "ótica do título");
      const lido = String(l.resumo_lido_em);
      const atual = liquido.get(c);
      if (atual == null || lido > atual.lido) liquido.set(c, { lido, cent: paraCentavos(l.resumo_val_liquido) });
    }
  }

  const planos = new Map<number, PlanoCaixa>();
  for (const [c, t] of conhecidos) {
    planos.set(c, planejarCaixaTitulo({
      status: String(t.status_titulo ?? ""),
      documentoCentavos: paraCentavos(t.valor_documento),
      pagoAtestadoCentavos: paraCentavos(t[L.pago]),
      liquidoVigenteCentavos: liquido.get(c)?.cent ?? null,
    }, baixas.get(c) ?? []));
  }
  return { titulosExtras, planos };
}

/** Contagem por modo/motivo para o detalhamento (o que entrou por baixa e o que degradou). */
export type ResumoCaixaPorBaixa = {
  titulos_por_baixa: number;
  valor_por_baixa: number;
  parciais_por_baixa: number;
  parciais_fora: Partial<Record<MotivoFora, number>>;
  liquidados_por_titulo: Partial<Record<MotivoTitulo, number>>;
};

export function novoResumoCaixaPorBaixa(): ResumoCaixaPorBaixa {
  return { titulos_por_baixa: 0, valor_por_baixa: 0, parciais_por_baixa: 0, parciais_fora: {}, liquidados_por_titulo: {} };
}
