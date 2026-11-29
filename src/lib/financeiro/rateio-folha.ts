// Rateio GERENCIAL da folha (item 8 das pendências da DRE). Fonte única: RPC `fin_rateio_folha_ano`
// (db/2026-11-29-fin-rateio-folha.sql), contrato `rateio-folha-v1`. Leitores: a linha "Folha rateada
// (gerencial)" da DRE e o ponto de equilíbrio — os dois leem ESTE parser, nunca uma conta própria.
//
//   folha do grupo (2.03.* das 3 empresas) × % da receita bruta do mês sem intercompany.
//   ajuste = folha rateada − folha própria; Σ ajuste entre as empresas = 0 (a DRE por CNPJ não muda).
//
// Money-path: ausente ≠ zero. Mês com `motivo` sai sem número ("—" na tela, PE pendente); nunca R$ 0.

export type MotivoRateio =
  | 'sem_criterio'
  | 'criterio_ambiguo'
  | 'criterio_valor_fixo'
  | 'mapa_intercompany_ausente'
  | 'mapa_intercompany_desatualizado'
  | 'sem_snapshot'
  | 'snapshot_sem_composicao'
  | 'snapshot_defasado'
  | 'base_negativa'
  | 'receita_negativa'
  | 'intercompany_chave_ambigua'
  | 'intercompany_excede_receita'
  | 'sem_receita'
  | 'sem_folha';

const MOTIVOS = new Set<string>([
  'sem_criterio', 'criterio_ambiguo', 'criterio_valor_fixo', 'mapa_intercompany_ausente',
  'mapa_intercompany_desatualizado', 'sem_snapshot', 'snapshot_sem_composicao', 'snapshot_defasado', 'base_negativa', 'receita_negativa',
  'intercompany_chave_ambigua', 'intercompany_excede_receita', 'sem_receita', 'sem_folha',
]);

export const TEXTO_MOTIVO_RATEIO: Record<MotivoRateio, string> = {
  sem_criterio: 'Sem critério de rateio vigente para o mês.',
  criterio_ambiguo: 'Mais de um critério de rateio vigente para o mês.',
  criterio_valor_fixo: 'Mês sob o critério antigo de valor fixo — sem rateio mensal por receita.',
  mapa_intercompany_ausente: 'Sem o mapa de contrapartes intercompany — não dá para tirar a venda entre as empresas.',
  mapa_intercompany_desatualizado: 'Mapa de contrapartes intercompany com mais de 7 dias.',
  sem_snapshot: 'Falta a DRE de competência de alguma empresa do grupo no mês.',
  snapshot_sem_composicao: 'DRE de alguma empresa sem a composição por linha (recalcule a DRE do mês).',
  snapshot_defasado: 'Venda intercompany do mês mudou depois do cálculo da DRE — recalcule a DRE do mês.',
  base_negativa: 'Venda intercompany maior que a receita bruta de alguma empresa — rateio suspenso.',
  receita_negativa: 'Receita bruta negativa em alguma empresa — rateio suspenso.',
  intercompany_chave_ambigua: 'Venda intercompany numa categoria com mais de uma linha da DRE.',
  intercompany_excede_receita: 'Venda intercompany maior que a receita da categoria — DRE desatualizada?',
  sem_receita: 'Sem receita bruta no grupo no mês.',
  sem_folha: 'Sem folha (2.03.*) no grupo no mês.',
};

export interface RateioEmpresa {
  company: string;
  receitaBruta: number;
  receitaIntercompany: number;
  base: number;
  receitaExtratoSemContraparte: number;
  folhaPropria: number;
  /** null quando o mês degradou (motivo ≠ null). */
  pct: number | null;
  folhaRateada: number | null;
  ajuste: number | null;
}

export interface RateioFolhaMes {
  ano: number;
  mes: number;
  motivo: MotivoRateio | null;
  confianca: 'alta' | 'baixa' | null;
  motivosConfianca: string[];
  folhaGrupo: number | null;
  baseGrupo: number | null;
  origem: string | null;
  empresas: RateioEmpresa[];
}

export class ContratoRateioInvalido extends Error {
  constructor(detalhe: string) {
    super(`Rateio da folha: resposta fora do contrato (${detalhe})`);
    this.name = 'ContratoRateioInvalido';
  }
}

const CONTRATO = 'rateio-folha-v1';

function numOuNull(v: unknown, campo: string): number | null {
  if (v === null || v === undefined) return null;
  if (typeof v !== 'number' || !Number.isFinite(v)) throw new ContratoRateioInvalido(`${campo} não numérico`);
  return v;
}

function num(v: unknown, campo: string): number {
  const n = numOuNull(v, campo);
  if (n === null) throw new ContratoRateioInvalido(`${campo} ausente`);
  return n;
}

function obj(v: unknown, campo: string): Record<string, unknown> {
  if (v == null || typeof v !== 'object' || Array.isArray(v)) throw new ContratoRateioInvalido(`${campo} não é objeto`);
  return v as Record<string, unknown>;
}

function lerMes(v: unknown, i: number): RateioFolhaMes {
  const m = obj(v, `mês ${i}`);
  if (m.versao !== CONTRATO) throw new ContratoRateioInvalido(`versão ${JSON.stringify(m.versao ?? null)}`);
  const motivo = m.motivo == null ? null : String(m.motivo);
  if (motivo !== null && !MOTIVOS.has(motivo)) throw new ContratoRateioInvalido(`motivo desconhecido ${motivo}`);
  const confianca = m.confianca == null ? null : m.confianca;
  if (confianca !== null && confianca !== 'alta' && confianca !== 'baixa') throw new ContratoRateioInvalido('confiança');
  if (!Array.isArray(m.empresas)) throw new ContratoRateioInvalido('empresas não é lista');
  const onde = `${String(m.ano)}-${String(m.mes)}`;
  const empresas = m.empresas.map((e, j): RateioEmpresa => {
    const o = obj(e, `${onde}.empresas[${j}]`);
    const c = `${onde}.${String(o.company)}`;
    const r: RateioEmpresa = {
      company: String(o.company),
      receitaBruta: num(o.receita_bruta, `${c}.receita_bruta`),
      receitaIntercompany: num(o.receita_intercompany, `${c}.receita_intercompany`),
      base: num(o.base, `${c}.base`),
      receitaExtratoSemContraparte: num(o.receita_extrato_sem_contraparte, `${c}.receita_extrato_sem_contraparte`),
      folhaPropria: num(o.folha_propria, `${c}.folha_propria`),
      pct: numOuNull(o.pct, `${c}.pct`),
      folhaRateada: numOuNull(o.folha_rateada, `${c}.folha_rateada`),
      ajuste: numOuNull(o.ajuste, `${c}.ajuste`),
    };
    // Apurado ⇒ os três números existem; degradado ⇒ nenhum. Meio-termo é contrato quebrado.
    const nulos = [r.pct, r.folhaRateada, r.ajuste].filter((x) => x === null).length;
    if (motivo === null ? nulos !== 0 : nulos !== 3) throw new ContratoRateioInvalido(`${c} números incoerentes com o motivo`);
    return r;
  });
  if (motivo === null) {
    // Soma zero é o invariante da linha gerencial: se não fecha, a tela não mostra.
    const soma = empresas.reduce((s, e) => s + (e.ajuste as number), 0);
    if (empresas.length < 2 || Math.abs(soma) > 0.005) throw new ContratoRateioInvalido(`${onde} Σ ajuste = ${soma}`);
  }
  return {
    ano: num(m.ano, 'ano'),
    mes: num(m.mes, 'mes'),
    motivo: motivo as MotivoRateio | null,
    confianca: confianca as 'alta' | 'baixa' | null,
    motivosConfianca: Array.isArray(m.motivos_confianca) ? m.motivos_confianca.map(String) : [],
    folhaGrupo: numOuNull(m.folha_grupo, `${onde}.folha_grupo`),
    baseGrupo: numOuNull(m.base_grupo, `${onde}.base_grupo`),
    origem: m.origem == null ? null : String(m.origem),
    empresas,
  };
}

/** Lê a resposta de `fin_rateio_folha_ano` (12 meses). Fora do contrato LANÇA. */
export function lerRateioFolhaAno(resp: unknown): RateioFolhaMes[] {
  if (!Array.isArray(resp) || resp.length !== 12) throw new ContratoRateioInvalido('esperava 12 meses');
  return resp.map(lerMes);
}

/** Estado da linha gerencial de UMA empresa num mês: valor (com confiança) ou ausência com motivo. */
export type CelulaRateio =
  | { estado: 'valor'; ajuste: number; confianca: 'alta' | 'baixa'; texto: string }
  | { estado: 'ausente'; texto: string };

export function celulaRateio(mes: RateioFolhaMes | undefined, company: string): CelulaRateio {
  if (!mes) return { estado: 'ausente', texto: 'Rateio do mês não carregado.' };
  if (mes.motivo) return { estado: 'ausente', texto: TEXTO_MOTIVO_RATEIO[mes.motivo] };
  const e = mes.empresas.find((x) => x.company === company);
  if (!e || e.ajuste === null || e.pct === null) return { estado: 'ausente', texto: 'Empresa fora do critério de rateio.' };
  const fmt = (v: number) => v.toLocaleString('pt-BR', { style: 'currency', currency: 'BRL' });
  const partes = [
    `${(e.pct * 100).toFixed(1)}% da base do grupo (receita ${fmt(e.receitaBruta)} − intercompany ${fmt(e.receitaIntercompany)})`,
    `folha do grupo ${fmt(mes.folhaGrupo ?? 0)} → rateada ${fmt(e.folhaRateada ?? 0)}, própria ${fmt(e.folhaPropria)}`,
    ...mes.motivosConfianca,
  ];
  return { estado: 'valor', ajuste: e.ajuste, confianca: mes.confianca ?? 'baixa', texto: partes.join(' · ') };
}

/**
 * Custo de folha RATEADO que o ponto de equilíbrio soma aos fixos nos meses do TTM: Σ ajuste da empresa
 * (o ajuste já desconta a folha própria que está no snapshot — por isso não há dupla contagem). Qualquer
 * mês do TTM sem rateio ⇒ null com o motivo (o PE fica "pendente", nunca soma R$ 0).
 */
export function ajusteTtm(
  meses: { ano: number; mes: number }[],
  rateios: RateioFolhaMes[],
  company: string,
): { ttm: number; origem: string | null } | { ttm: null; motivo: string } {
  let ttm = 0;
  let origem: string | null = null;
  for (const m of meses) {
    const r = rateios.find((x) => x.ano === m.ano && x.mes === m.mes);
    const c = celulaRateio(r, company);
    if (c.estado !== 'valor') return { ttm: null, motivo: `${String(m.mes).padStart(2, '0')}/${m.ano}: ${c.texto}` };
    ttm += c.ajuste;
    origem = r?.origem ?? origem;
  }
  return { ttm: Math.round(ttm * 100) / 100, origem };
}
