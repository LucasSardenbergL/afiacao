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
// Regras (puras em `planejarCaixaTitulo`; tudo em centavos inteiros). Princípio: um mês recebe a soma
// das baixas DATADAS nele; o único valor que não é baixa é o RESTANTE da liquidação (documento −
// anteriores), e só quando o título está conciliado. Nunca o documento cheio depois de baixa anterior.
//   PAGTO PARCIAL (pago atestado pelo sync v1.24) → cada baixa no mês dela, se a soma não passa do
//     pago atestado (+2 centavos). Soma menor = baixa sem identidade/ainda não lida: as datadas entram
//     (são caixa observado) e o caso é contado. Soma MAIOR (fantasma) ou pago NULL ou nenhuma baixa
//     → FORA, contado — nunca vencimento, emissão ou hoje (ausente ≠ zero).
//   Liquidado (RECEBIDO/PAGO/LIQUIDADO) com ≥ 2 baixas, ou com 1 baixa NÃO conciliada → cada mês
//     recebe as suas baixas (o MESMO valor que entrou enquanto era parcial ⇒ mês congelado não
//     diverge), com teto acumulado = documento. O mês da última recebe o restante `documento −
//     anteriores` SE conciliado: a ótica do título (última versão relida) diz `resumo_liquidado` E a
//     soma = líquido dela ±1 centavo (régua do DFC `pendente_conciliacao`). Senão (baixa final ainda
//     não lida, fantasma, ótica defasada), só as baixas dele — e o caso é contado.
//     Todo ex-parcial tem ≥ 2 baixas quando completo, ou 1 não conciliada enquanto a final não chega:
//     a data bancária do parcial nunca se mistura com a data da ótica do título no MESMO título.
//   1 baixa conciliada, ou outros status → comportamento de antes (`modo: "titulo"`).
// Transição: meses CONGELADOS calculados na v1.24 não têm a parte paga dos parciais, e a v1.25 a
// desconta na liquidação ⇒ recalcular a DRE caixa de TODO o histórico depois do deploy (diário).
//
// Leitura (`carregarCaixaPorBaixa`): erro LANÇA (mapa vazio fabricado contaria o título no mês
// errado), keyset + teto via `paginarComTeto`, `in` em lotes.

import { type BancoTitulos, paginarComTeto, type TabelaTitulos } from "./titulos-dre.ts";

export const CONTRATO_CAIXA_POR_BAIXA = "caixa-por-baixa-v1";
const STATUS_PARCIAL = "PAGTO PARCIAL";
const STATUS_LIQUIDADO = new Set(["RECEBIDO", "PAGO", "LIQUIDADO"]);
/** Casamento soma das baixas × pago atestado. */
const TOLERANCIA_CASA_CENTAVOS = 2;
/** Conciliação (régua do DFC): |soma − líquido vigente| ≤ 0,01. */
const TOLERANCIA_LIQUIDO_CENTAVOS = 1;
/** Valores por requisição no `in` (URL do PostgREST). */
const LOTE_CODIGOS = 150;

export type BaixaCC = { data: string; centavos: number };

type MotivoFora = "pago_nao_atestado" | "sem_baixa_datada" | "baixa_excede_pago";
/** Por baixa, mas com ressalva (contada): o que entrou é só o observado, sem o restante. */
type Ressalva =
  | "parcial_baixa_faltando"
  | "liquidacao_nao_conciliada"
  | "documento_ausente"
  | "anteriores_cobrem_documento"
  | "resto_quitado_fora_do_caixa";

export type PlanoCaixa =
  | { modo: "por_baixa"; porMes: Map<string, number>; ressalva: Ressalva | null } // "YYYY-MM" → centavos
  | { modo: "fora"; motivo: MotivoFora }
  | { modo: "titulo" };

function paraCentavos(v: unknown): number | null {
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
    /** `resumo_liquidado` da última versão relida da ótica do título; null = sem leitura. */
    liquidadoVigente?: boolean | null;
    /** Data de baixa DERIVADA (`v_titulo_baixas`), a que o caminho de antes usa; null = sem. */
    dataBaixaDerivada?: string | null;
  },
  baixas: readonly BaixaCC[],
): PlanoCaixa {
  const soma = baixas.reduce((s, b) => s + b.centavos, 0);

  if (t.status === STATUS_PARCIAL) {
    if (t.pagoAtestadoCentavos == null) return { modo: "fora", motivo: "pago_nao_atestado" };
    if (baixas.length === 0) return { modo: "fora", motivo: "sem_baixa_datada" };
    if (soma > t.pagoAtestadoCentavos + TOLERANCIA_CASA_CENTAVOS) return { modo: "fora", motivo: "baixa_excede_pago" };
    const faltando = soma < t.pagoAtestadoCentavos - TOLERANCIA_CASA_CENTAVOS;
    return { modo: "por_baixa", porMes: somarPorMes(baixas), ressalva: faltando ? "parcial_baixa_faltando" : null };
  }

  if (!STATUS_LIQUIDADO.has(t.status) || baixas.length === 0) return { modo: "titulo" };
  // Conciliado = a ótica do título (última versão RELIDA) diz liquidado E a soma das baixas é o líquido
  // dela. Só `|soma − líquido|` não basta: CC e ótica vêm do mesmo ListarMovimentos e podem estar
  // igualmente defasadas enquanto o ListarContas* já diz RECEBIDO.
  const conciliado = t.liquidadoVigente === true && t.liquidoVigenteCentavos != null &&
    Math.abs(soma - t.liquidoVigenteCentavos) <= TOLERANCIA_LIQUIDO_CENTAVOS;
  // 1 baixa com a ótica LIQUIDADA: o caminho de antes (data derivada, documento). Se a soma não bate
  // com o líquido, o que falta é baixa SEM identidade (sem nCodBaixa), não atraso: CC e ótica chegam no
  // mesmo ListarMovimentos. Medido em prod (v1.25, 01/12): por baixa, CP da oben pagos por inteiro
  // entravam com 31,7% e 92,2% do documento (despesa set −1,7%, out −0,9%). 1 baixa com a ótica NÃO
  // liquidada (ou sem ótica) pode ser a parcial de um título cuja baixa final ainda não chegou —
  // documento cheio no mês dela dobraria: vai por baixa.
  if (baixas.length === 1 && t.liquidadoVigente === true) {
    // v1.28 (revisão Fable, P2-1): o caminho de antes põe o documento INTEIRO no mês da data derivada.
    // Se esse mês é POSTERIOR ao da baixa bancária, a baixa foi uma parcial (que já entrou no mês dela
    // enquanto o título era PAGTO PARCIAL, e o mês pode ter congelado) e o resto foi quitado fora do
    // caixa ou sem nCodBaixa (COMP/DEV/MAN, valor 0): documento cheio dobraria a parcial. Então: a
    // baixa no mês dela, o resto no mês da quitação — total = documento, mês congelado inalterado.
    const mesCC = baixas[0].data.slice(0, 7);
    const mesDerivado = t.dataBaixaDerivada?.slice(0, 7) ?? null;
    if (mesDerivado == null || mesDerivado <= mesCC || t.documentoCentavos == null) return { modo: "titulo" };
    const daBaixa = Math.min(baixas[0].centavos, t.documentoCentavos);
    return {
      modo: "por_baixa",
      porMes: new Map([[mesCC, daBaixa], [mesDerivado, t.documentoCentavos - daBaixa]]),
      ressalva: "resto_quitado_fora_do_caixa",
    };
  }
  const porMes = somarPorMes(baixas);
  if (t.documentoCentavos == null) return { modo: "por_baixa", porMes, ressalva: "documento_ausente" };
  // Teto acumulado = documento, mês a mês (o parcial nunca passa do pago atestado ≤ documento, então o
  // teto não muda o que um mês recebeu enquanto o título era parcial).
  const meses = [...porMes.keys()].sort();
  const ultimo = meses[meses.length - 1];
  let acumulado = 0;
  for (const m of meses) {
    const livre = t.documentoCentavos - acumulado; // ≥ 0: cada mês soma no máximo `livre`
    const v = m === ultimo && conciliado ? livre : Math.min(porMes.get(m)!, livre);
    porMes.set(m, v);
    acumulado += v;
  }
  const restanteZero = porMes.get(ultimo) === 0;
  const ressalva: Ressalva | null = !conciliado
    ? "liquidacao_nao_conciliada"
    : restanteZero ? "anteriores_cobrem_documento" : null;
  return { modo: "por_baixa", porMes, ressalva };
}

export type DecisaoCaixa =
  | { acao: "pular"; motivoFora: MotivoFora | null }
  | { acao: "por_baixa"; centavos: number; ressalva: Ressalva | null }
  | { acao: "titulo" };

/**
 * O que o `calcularDRE` (caixa) faz com UM título no mês `mesChave` ("YYYY-MM"). `titulo` = caminho
 * de antes (baixa derivada/vencimento, documento). PAGTO PARCIAL NUNCA vai por `titulo` — sem plano
 * (não deveria acontecer: a leitura planeja todo título que traz) é pulado, nunca datado pelo venc.
 */
export function decidirCaixaDoTitulo(plano: PlanoCaixa | undefined, status: unknown, mesChave: string): DecisaoCaixa {
  if (plano?.modo === "fora") return { acao: "pular", motivoFora: plano.motivo };
  if (plano?.modo === "por_baixa") {
    const c = plano.porMes.get(mesChave) ?? 0;
    return c === 0 ? { acao: "pular", motivoFora: null } : { acao: "por_baixa", centavos: c, ressalva: plano.ressalva };
  }
  if (status === STATUS_PARCIAL) return { acao: "pular", motivoFora: null };
  return { acao: "titulo" };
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
  /** Liquidados em que documento, soma das baixas e líquido da ótica são IGUAIS (sem desconto, mora nem falta). */
  baixaIntegral: Set<number>;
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
    /** Mapa código → data de baixa derivada (o mesmo `baixaMap` do caminho de antes). */
    baixaDerivada: ReadonlyMap<number, string>;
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

  // 5. Líquido vigente (ótica do título, última RELIDA) — para liquidados com baixa.
  const precisamLiquido = codigos.filter((c) =>
    (baixas.get(c)?.length ?? 0) >= 1 && STATUS_LIQUIDADO.has(String(conhecidos.get(c)!.status_titulo))
  );
  const liquido = new Map<number, { lido: string; cent: number | null; liquidado: boolean | null }>();
  for (const lote of lotes(precisamLiquido, LOTE_CODIGOS)) {
    const linhas = await paginarComTeto(
      db, "fin_movimentacoes", "omie_codigo_lancamento, resumo_val_liquido, resumo_liquidado, resumo_lido_em",
      (q) =>
        q.eq("company", p.company).eq("categoria_descricao", L.otica).eq("tipo", L.tipo)
          .gt("resumo_lido_em", "1900-01-01").in("omie_codigo_lancamento", lote),
      `${rotulo} liquido-vigente`,
    );
    for (const l of linhas) {
      const c = codigoSeguro(l.omie_codigo_lancamento, "ótica do título");
      const lido = String(l.resumo_lido_em);
      const atual = liquido.get(c);
      if (atual == null || lido > atual.lido) liquido.set(c, {
        lido,
        cent: paraCentavos(l.resumo_val_liquido),
        liquidado: typeof l.resumo_liquidado === "boolean" ? l.resumo_liquidado : null,
      });
    }
  }

  const planos = new Map<number, PlanoCaixa>();
  const baixaIntegral = new Set<number>();
  for (const [c, t] of conhecidos) {
    const documento = paraCentavos(t.valor_documento);
    const doTitulo = baixas.get(c) ?? [];
    // O líquido da ótica pega a baixa SEM nCodBaixa (ex.: mora lançada à parte), que a soma não enxerga.
    const otica = liquido.get(c);
    if (
      doTitulo.length > 0 && otica?.liquidado === true && otica.cent === documento && STATUS_LIQUIDADO.has(String(t.status_titulo)) &&
      doTitulo.reduce((s, b) => s + b.centavos, 0) === documento
    ) baixaIntegral.add(c);
    planos.set(c, planejarCaixaTitulo({
      status: String(t.status_titulo ?? ""),
      documentoCentavos: paraCentavos(t.valor_documento),
      pagoAtestadoCentavos: paraCentavos(t[L.pago]),
      liquidoVigenteCentavos: liquido.get(c)?.cent ?? null,
      liquidadoVigente: liquido.get(c)?.liquidado ?? null,
      dataBaixaDerivada: p.baixaDerivada.get(c) ?? null,
    }, baixas.get(c) ?? []));
  }
  return { titulosExtras, planos, baixaIntegral };
}

/** Contagem por modo/motivo para o detalhamento (o que entrou por baixa e o que degradou). */
export type ResumoCaixaPorBaixa = {
  titulos_por_baixa: number;
  valor_por_baixa: number;
  parciais_por_baixa: number;
  parciais_fora: Partial<Record<MotivoFora, number>>;
  /** Títulos que entraram por baixa NESTE mês com ressalva (só o observado, sem restante). */
  com_ressalva: Partial<Record<Ressalva, number>>;
};

export function novoResumoCaixaPorBaixa(): ResumoCaixaPorBaixa {
  return { titulos_por_baixa: 0, valor_por_baixa: 0, parciais_por_baixa: 0, parciais_fora: {}, com_ressalva: {} };
}
