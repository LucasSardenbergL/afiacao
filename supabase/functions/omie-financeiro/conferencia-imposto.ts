// v1.38 — conferência do imposto sobre o lucro (presumido) e do DAS (Simples): compara o que foi LANÇADO
// com o período que a guia PAGA. Até a v1.37 cada mês era comparado com 1/3 do trimestre CORRENTE (ou
// com a receita do próprio mês, no Simples): a guia de janeiro paga o 4º trimestre, e fevereiro e março
// não têm guia. Diário: docs/historico/dre-pix-sem-titulo-e-conferencia-imposto.md.
//
//   presumido — a guia lançada no trimestre T paga T-1. Compara o ACUMULADO do trimestre até o mês com
//               o IRPJ+CSLL de T-1. No CAIXA a lei aceita 3 quotas: até o k-ésimo mês o mínimo é k/3.
//   simples   — a guia lançada no mês M paga a receita de M-1.
//
// Ausente ≠ zero: sem a receita do período ou sem os meses anteriores do trimestre, `sem_base`; antes de
// o mês terminar, `aguardando_prazo`. Só `nada_lancado`, `nao_esperado`, `abaixo` e `acima` geram aviso. É conferência:
// não entra no resultado, e quem confirma o valor devido é o contador.

const VERSAO_CONFERENCIA_IMPOSTO = "conferencia-imposto-v1";
/** Folga antes de avisar. Medido nas guias da Oben: 3% a 11% acima do teórico. */
const TOLERANCIA_PCT = 25;

type SituacaoImposto =
  | "sem_base" | "aguardando_prazo" | "sem_imposto_esperado" | "nao_esperado" | "nada_lancado" | "abaixo" | "acima" | "em_quotas" | "dentro";

interface AnoMes { ano: number; mes: number }
export interface PeriodoGuia {
  /** Rótulo do período que a guia paga: "4º trimestre de 2025" ou "11/2026". */
  rotulo: string;
  /** Meses cuja receita é a base da guia. */
  mesesBase: AnoMes[];
  /** Meses do MESMO trimestre, antes do atual, em que parte da guia pode ter sido lançada. */
  mesesAnteriores: number[];
  /** 1, 2 ou 3: posição do mês no trimestre (Simples: sempre 3 = a guia inteira já é devida). */
  quota: 1 | 2 | 3;
}

export function periodoDaGuia(regimeTrib: "simples" | "presumido", ano: number, mes: number): PeriodoGuia {
  if (regimeTrib === "simples") {
    const base = mes === 1 ? { ano: ano - 1, mes: 12 } : { ano, mes: mes - 1 };
    return { rotulo: `${String(base.mes).padStart(2, "0")}/${base.ano}`, mesesBase: [base], mesesAnteriores: [], quota: 3 };
  }
  const tri = Math.floor((mes - 1) / 3); // 0..3
  const triBase = tri === 0 ? 3 : tri - 1;
  const anoBase = tri === 0 ? ano - 1 : ano;
  const inicio = tri * 3 + 1;
  return {
    rotulo: `${triBase + 1}º trimestre de ${anoBase}`,
    mesesBase: [1, 2, 3].map((i) => ({ ano: anoBase, mes: triBase * 3 + i })),
    mesesAnteriores: [inicio, inicio + 1].filter((m) => m < mes),
    quota: (mes - inicio + 1) as 1 | 2 | 3,
  };
}

/** Soma a receita dos meses da base; `null` se faltar QUALQUER um (parcial subestimaria o imposto). */
export function receitaDaBase(
  historico: readonly { ano: number; mes: number; receita_bruta: number | null }[],
  meses: readonly AnoMes[],
): number | null {
  let soma = 0;
  for (const m of meses) {
    const h = historico.find((x) => x.ano === m.ano && x.mes === m.mes);
    if (h == null || h.receita_bruta == null) return null;
    const v = Number(h.receita_bruta);
    if (!Number.isFinite(v)) return null;
    soma += Math.round(v * 100); // centavos inteiros: a faixa do Simples é um limite exato
  }
  return soma / 100;
}

/** Linhas da leitura auxiliar; fora do formato LANÇA (o chamador trata como falha de leitura). */
export function lerAnteriores(data: unknown): { mes: number; impostos: unknown }[] {
  if (!Array.isArray(data) || data.some((l) => l == null || typeof l.mes !== "number")) {
    throw new Error("snapshots anteriores fora do formato");
  }
  return data;
}

/**
 * IRPJ+CSLL dos snapshots anteriores do trimestre. `null` se faltar mês ou se `impostos` não for objeto.
 * Chave ausente DENTRO do objeto é zero de verdade: o motor só grava a linha que teve lançamento.
 */
export function lancadoNosMesesAnteriores(
  linhas: readonly { mes: number; impostos: unknown }[],
  meses: readonly number[],
): number | null {
  let soma = 0;
  for (const m of meses) {
    const imp = linhas.find((l) => l.mes === m)?.impostos;
    if (imp == null || typeof imp !== "object" || Array.isArray(imp)) return null;
    for (const k of ["irpj", "csll"]) {
      const bruto = (imp as Record<string, unknown>)[k];
      if (bruto === undefined) continue;
      if (typeof bruto !== "number" || !Number.isFinite(bruto)) return null;
      soma += bruto;
    }
  }
  return soma;
}

export interface ConferenciaImposto {
  versao: typeof VERSAO_CONFERENCIA_IMPOSTO;
  imposto: "DAS" | "IRPJ+CSLL";
  periodo: string;
  esperado: number | null;
  lancado: number | null;
  delta_pct: number | null;
  situacao: SituacaoImposto;
}

const centavos = (v: number | null) => (v == null || !Number.isFinite(v) ? null : Math.round(v * 100));

export function conferirImposto(p: {
  regimeTrib: "simples" | "presumido";
  regime: "caixa" | "competencia";
  periodo: PeriodoGuia;
  esperado: number | null;
  lancado: number | null;
  /** O mês do DRE já terminou? Antes disso a guia ainda pode chegar. */
  mesEncerrado: boolean;
}): ConferenciaImposto {
  // Tudo em centavos INTEIROS: em ponto flutuante o limite exato de 25% virava aviso.
  const esp = centavos(p.esperado);
  const lan = centavos(p.lancado);
  const saida = (situacao: SituacaoImposto, comDelta = false): ConferenciaImposto => ({
    versao: VERSAO_CONFERENCIA_IMPOSTO,
    imposto: p.regimeTrib === "simples" ? "DAS" : "IRPJ+CSLL",
    periodo: p.periodo.rotulo,
    esperado: esp == null ? null : esp / 100,
    lancado: lan == null ? null : lan / 100,
    delta_pct: comDelta && esp != null && lan != null && esp > 0 ? (lan - esp) / esp : null,
    situacao,
  });
  if (esp == null || lan == null) return saida("sem_base");
  if (esp <= 0) return saida(lan > 0 ? "nao_esperado" : "sem_imposto_esperado");
  // Excesso já é fato, mesmo com o mês aberto; falta só se conclui depois do prazo.
  if (lan * 100 > esp * (100 + TOLERANCIA_PCT)) return saida("acima", true);
  if (!p.mesEncerrado) return saida("aguardando_prazo");
  if (lan <= 0) return saida("nada_lancado", true);
  if (lan * 100 >= esp * (100 - TOLERANCIA_PCT)) return saida("dentro", true);
  const { quota } = p.periodo;
  const aceitaQuota = p.regimeTrib === "presumido" && p.regime === "caixa" && quota < 3;
  if (aceitaQuota && lan * 300 >= esp * quota * (100 - TOLERANCIA_PCT)) return saida("em_quotas");
  return saida("abaixo", true);
}

/**
 * Monta a conferência a partir dos snapshots. As fórmulas do imposto e o regime vigente vêm de fora
 * (index.ts, espelho de dre-helpers.ts). Mudou de regime entre a base e o mês → `sem_base`: a guia de
 * janeiro/2023 da colacor ainda era do Simples.
 */
export function montarConferenciaImposto(p: {
  regime: "caixa" | "competencia";
  ano: number;
  mes: number;
  regimeVigente: (ano: number, mes: number) => "simples" | "presumido";
  historico: readonly { ano: number; mes: number; receita_bruta: number | null }[];
  /** Impostos do DRE do mês (ausente = nada lançado: o motor só grava a linha que teve lançamento). */
  impostosDoMes: Record<string, number | undefined>;
  /** Snapshots anteriores do trimestre; `null` = a leitura falhou. */
  anteriores: readonly { mes: number; impostos: unknown }[] | null;
  esperadoSimples: (rbt12: number, receitaMes: number) => number | null;
  esperadoPresumido: (receitaTrimestre: number) => number | null;
  mesEncerrado: boolean;
}): ConferenciaImposto {
  const regimeTrib = p.regimeVigente(p.ano, p.mes);
  const periodo = periodoDaGuia(regimeTrib, p.ano, p.mes);
  const mesmoRegime = periodo.mesesBase.every((m) => p.regimeVigente(m.ano, m.mes) === regimeTrib);
  const receita = mesmoRegime ? receitaDaBase(p.historico, periodo.mesesBase) : null;
  let esperado: number | null = null;
  let lancado: number | null;
  if (regimeTrib === "simples") {
    // RBT12 exige os 12 meses anteriores: histórico parcial baixaria a faixa e fabricaria a alíquota.
    const [base] = periodo.mesesBase;
    const rbt12 = receitaDaBase(p.historico, dozeMesesAntes(base));
    if (receita === 0) esperado = 0;
    else if (receita != null && rbt12 != null && rbt12 > 0) esperado = p.esperadoSimples(rbt12, receita);
    lancado = p.impostosDoMes.das ?? 0;
  } else {
    if (receita != null) esperado = p.esperadoPresumido(receita);
    const antes = periodo.mesesAnteriores.length === 0
      ? 0
      : p.anteriores == null ? null : lancadoNosMesesAnteriores(p.anteriores, periodo.mesesAnteriores);
    lancado = antes == null ? null : antes + (p.impostosDoMes.irpj ?? 0) + (p.impostosDoMes.csll ?? 0);
  }
  return conferirImposto({ regimeTrib, regime: p.regime, periodo, esperado, lancado, mesEncerrado: p.mesEncerrado });
}

export function dozeMesesAntes(m: AnoMes): AnoMes[] {
  return Array.from({ length: 12 }, (_, i) => {
    const idx = m.ano * 12 + (m.mes - 1) - (i + 1);
    return { ano: Math.floor(idx / 12), mes: (idx % 12) + 1 };
  });
}

/** Aviso para a lista de confiança; `null` quando não há o que conferir. */
export function motivoConferenciaImposto(c: ConferenciaImposto, regime: "caixa" | "competencia"): string | null {
  const verbo = regime === "caixa" ? "pago" : "lançado";
  const esperado = `esperado cerca de R$ ${(c.esperado ?? 0).toFixed(2)}`;
  if (c.situacao === "nada_lancado" && (c.lancado ?? 0) < 0) {
    return `${c.imposto} de ${c.periodo}: saldo negativo de R$ ${Math.abs(c.lancado ?? 0).toFixed(2)}, com estorno maior que o ${verbo} (${esperado}) — conferir com o contador.`;
  }
  if (c.situacao === "nada_lancado") {
    return `Nenhum ${c.imposto} ${verbo} para ${c.periodo} (${esperado}) — conferir se a guia foi ${regime === "caixa" ? "paga e baixada" : "lançada"} no Omie.`;
  }
  if (c.situacao === "nao_esperado" && c.lancado != null) {
    return `${c.imposto}: R$ ${c.lancado.toFixed(2)} ${verbo} para ${c.periodo}, período sem receita na DRE — conferir com o contador.`;
  }
  if ((c.situacao === "abaixo" || c.situacao === "acima") && c.delta_pct != null && c.lancado != null) {
    return `${c.imposto} de ${c.periodo}: R$ ${c.lancado.toFixed(2)} ${verbo}, ${Math.abs(c.delta_pct * 100).toFixed(0)}% ${c.situacao} do esperado (${esperado}) — conferir com o contador.`;
  }
  return null;
}
