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
// o mês terminar, `aguardando_prazo`. Só `nada_lancado`, `abaixo` e `acima` geram aviso. É conferência:
// não entra no resultado, e quem confirma o valor devido é o contador.

const VERSAO_CONFERENCIA_IMPOSTO = "conferencia-imposto-v1";
/** Folga antes de avisar. Medido nas guias da Oben: 3% a 11% acima do teórico. */
const TOLERANCIA = 0.25;

export type SituacaoImposto =
  | "sem_base" | "aguardando_prazo" | "sem_imposto_esperado" | "nada_lancado" | "abaixo" | "acima" | "em_quotas" | "dentro";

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
    soma += v;
  }
  return soma;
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

const r2 = (v: number) => Math.round(v * 100) / 100;

export function conferirImposto(p: {
  regimeTrib: "simples" | "presumido";
  regime: "caixa" | "competencia";
  periodo: PeriodoGuia;
  esperado: number | null;
  lancado: number | null;
  /** O mês do DRE já terminou? Antes disso a guia ainda pode chegar. */
  mesEncerrado: boolean;
}): ConferenciaImposto {
  const saida = (situacao: SituacaoImposto, delta: number | null = null): ConferenciaImposto => ({
    versao: VERSAO_CONFERENCIA_IMPOSTO,
    imposto: p.regimeTrib === "simples" ? "DAS" : "IRPJ+CSLL",
    periodo: p.periodo.rotulo,
    esperado: p.esperado == null ? null : r2(p.esperado),
    lancado: p.lancado == null ? null : r2(p.lancado),
    delta_pct: delta,
    situacao,
  });
  const { esperado, lancado } = p;
  if (esperado == null || lancado == null || !Number.isFinite(esperado) || !Number.isFinite(lancado)) return saida("sem_base");
  if (esperado <= 0) return saida("sem_imposto_esperado");
  const delta = (lancado - esperado) / esperado;
  // Excesso já é fato, mesmo com o mês aberto; falta só se conclui depois do prazo.
  if (delta > TOLERANCIA) return saida("acima", delta);
  if (!p.mesEncerrado) return saida("aguardando_prazo");
  if (lancado <= 0) return saida("nada_lancado", delta);
  if (delta >= -TOLERANCIA) return saida("dentro", delta);
  const fracaoDevida = p.regime === "caixa" ? p.periodo.quota / 3 : 1;
  if (lancado >= esperado * fracaoDevida * (1 - TOLERANCIA)) return saida("em_quotas");
  return saida("abaixo", delta);
}

/** Aviso para a lista de confiança; `null` quando não há o que conferir. */
export function motivoConferenciaImposto(c: ConferenciaImposto, regime: "caixa" | "competencia"): string | null {
  const verbo = regime === "caixa" ? "pago" : "lançado";
  const esperado = `esperado cerca de R$ ${(c.esperado ?? 0).toFixed(2)}`;
  if (c.situacao === "nada_lancado") {
    return `Nenhum ${c.imposto} ${verbo} para ${c.periodo} (${esperado}) — conferir se a guia foi ${regime === "caixa" ? "paga e baixada" : "lançada"} no Omie.`;
  }
  if ((c.situacao === "abaixo" || c.situacao === "acima") && c.delta_pct != null && c.lancado != null) {
    return `${c.imposto} de ${c.periodo}: R$ ${c.lancado.toFixed(2)} ${verbo}, ${Math.abs(c.delta_pct * 100).toFixed(0)}% ${c.situacao} do esperado (${esperado}) — conferir com o contador.`;
  }
  return null;
}
