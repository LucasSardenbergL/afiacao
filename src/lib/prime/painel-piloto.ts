// Painel do piloto Prime (spec 2026-07-09 §6/§7, PR-5). Puro: recebe as linhas de `prime_painel_piloto()`
// (braço × mês relativo ao convite de cada cliente) e decide o que a tela afirma.
// Money-path: sem base, sem controle ou sem mês fechado de piloto, a resposta é `null` — nunca um "0%"
// que pareça medido. RECEITA é métrica PROVISÓRIA (o spec manda margem; decisão do founder 2026-12-10),
// e pedidos × títulos SC são séries separadas, nunca somadas (competência e base diferentes).
// PR-6 (decisão do founder 2026-12-12): MARGEM bruta só sobre item com CMC real, com piso de 80% de cobertura
// (receita de itens com CMC ÷ receita de itens) na base E no piloto de cada braço, e itens conciliados com o total
// dos pedidos — senão a margem do braço e o delta somem (nunca extrapolados para os itens sem custo).
// Limitação (Codex): a margem é a dos itens COBERTOS, a CMC atual; troca de mix entre itens com e sem CMC passa no
// piso — por isso a tela mostra a cobertura dos dois períodos lado a lado.
import type { PrimeExtratoMensal } from '@/types/prime';

export type BracoPiloto = 'oferta' | 'controle';

export interface LinhaPainelPiloto {
  braco: BracoPiloto;
  mes_relativo: number;
  clientes: number;
  clientes_com_compra: number;
  receita_pedidos: number;
  receita_servicos_sc: number;
  media_pedidos_por_cliente: number;
  media_servicos_sc_por_cliente: number;
  membros: number;
  aderiram: number;
  registrados_apos_convite: number;
  sc_sem_cliente_valor: number;
  membros_no_comparativo: number;
  horizonte: number;
  colisoes_identidade: number;
  receita_itens: number;
  /** NULL = mascarado: quem não tem private.cap_custo_ler não lê custo nem margem (a receita segue). */
  receita_itens_cmc: number | null;
  margem_cmc: number | null;
  media_margem_cmc_por_cliente: number | null;
}

/** Cobertura mínima de CMC real (receita de itens com custo ÷ receita de itens) para afirmar margem. */
export const PISO_COBERTURA_CMC = 0.8;
/** Diferença máxima entre Σ itens e Σ total dos pedidos: acima disso há pedido sem itens, preço nulo ou desconto não apurado. */
const TOLERANCIA_CONCILIACAO = 0.01;

/** Somas de um período (base −6..−1 ou piloto +1..+H) de um braço. */
interface PeriodoMargem {
  itens: number;
  /** NaN se alguma linha veio mascarada (null) — `0 + null === 0` fabricaria "cobertura 0%". */
  comCmc: number;
  pedidos: number;
  mascarado: boolean;
}

export type MotivoMargem = 'sem_permissao' | 'sem_itens' | 'nao_conciliado' | 'abaixo_piso';

/** Régua externa do spec §6 (case B2B distribuidor): inscritos +25% vs não-inscritos +5%. */
export const REGUA_EXTERNA = { oferta: 0.25, controle: 0.05 } as const;

export interface Serie {
  /** Receita média por cliente-mês nos meses −6..−1 (antes do convite). */
  base: number | null;
  /** Receita média por cliente-mês nos meses FECHADOS a partir do +1 (o mês 0 mistura antes/depois). */
  piloto: number | null;
  /** piloto / base − 1; null sem base positiva ou sem mês de piloto. */
  variacao: number | null;
}

export interface ResumoBraco {
  membros: number;
  /** Quem tem o mês +1 fechado e entra no comparativo (base e piloto sobre o MESMO conjunto). */
  noComparativo: number;
  aderiram: number;
  registradosAposConvite: number;
  pedidos: Serie;
  servicosSc: Serie;
  /** Margem bruta média por cliente-mês, só sobre itens com CMC real. */
  margem: Serie;
  /** Receita de itens com CMC ÷ receita de itens, na base e no piloto; null sem receita de itens no período. */
  coberturaCmc: { base: number | null; piloto: number | null };
  /** Por que a margem do braço não é afirmável; null = medida nos dois períodos. */
  motivoMargem: MotivoMargem | null;
}

export interface ResumoPainel {
  oferta: ResumoBraco | null;
  controle: ResumoBraco | null;
  /** Meses de piloto (+1..+H) comuns a todos do comparativo. */
  horizonte: number;
  /** Variação da oferta − variação do controle, por série; null se faltar qualquer lado ou houver bloqueio. */
  diferencaPedidos: number | null;
  diferencaServicosSc: number | null;
  /** null também quando a cobertura de CMC de qualquer braço, na base ou no piloto, fica abaixo do piso. */
  diferencaMargem: number | null;
  scSemClienteValor: number;
  colisoesIdentidade: number;
}

function serie(linhas: LinhaPainelPiloto[], campo: 'receita_pedidos' | 'receita_servicos_sc' | 'margem_cmc'): Serie {
  // Média ponderada por cliente-mês (Σ receita / Σ clientes): com entradas escalonadas, cada mês relativo
  // tem um número diferente de clientes — a média das médias daria peso igual a meses desiguais.
  const somar = (ls: LinhaPainelPiloto[]) => {
    const clientes = ls.reduce((a, l) => a + l.clientes, 0);
    return clientes > 0 ? ls.reduce((a, l) => a + (l[campo] as number), 0) / clientes : null;
  };
  const base = somar(linhas.filter((l) => l.mes_relativo < 0));
  const piloto = somar(linhas.filter((l) => l.mes_relativo >= 1));
  const variacao = base !== null && base > 0 && piloto !== null ? piloto / base - 1 : null;
  return { base, piloto, variacao };
}

function periodo(ls: LinhaPainelPiloto[]): PeriodoMargem {
  const mascarado = ls.some((l) => l.receita_itens_cmc === null || l.margem_cmc === null);
  return {
    itens: ls.reduce((a, l) => a + l.receita_itens, 0),
    comCmc: mascarado ? NaN : ls.reduce((a, l) => a + (l.receita_itens_cmc as number), 0),
    pedidos: ls.reduce((a, l) => a + l.receita_pedidos, 0),
    mascarado,
  };
}

/**
 * Ordem de gravidade: sem medição > dado não conciliado > cobertura curta. Cada teste é escrito como "NÃO passou"
 * (`!(x >= y)`): coluna ausente (front publicado antes da migration → `undefined` → NaN) reprova, nunca aprova.
 */
function motivoDoPeriodo(p: PeriodoMargem): MotivoMargem | null {
  if (p.mascarado) return 'sem_permissao';
  if (!(p.itens > 0)) return 'sem_itens';
  if (!(Math.abs(p.pedidos - p.itens) <= TOLERANCIA_CONCILIACAO * Math.abs(p.pedidos))) return 'nao_conciliado';
  // 5 × coberta ≥ 4 × total: comparação exata do piso de 80% (0,04/0,05 em ponto flutuante dá 0,7999…).
  if (!(5 * p.comCmc >= 4 * p.itens)) return 'abaixo_piso';
  return null;
}

/** Margem afirmável no braço: os dois períodos medidos, conciliados e no piso. */
export function margemConfiavel(b: ResumoBraco | null | undefined): boolean {
  return !!b && b.motivoMargem === null;
}

/** Sem item com CMC no período, a margem é NÃO MEDIDA (null), nunca R$ 0; variação só se o braço for afirmável. */
function serieMargem(
  linhas: LinhaPainelPiloto[],
  base: PeriodoMargem,
  piloto: PeriodoMargem,
  motivo: MotivoMargem | null,
): Serie {
  if (motivo === 'sem_permissao') return { base: null, piloto: null, variacao: null };
  const s = serie(linhas, 'margem_cmc');
  return {
    base: base.comCmc > 0 ? s.base : null,
    piloto: piloto.comCmc > 0 ? s.piloto : null,
    variacao: motivo === null ? s.variacao : null,
  };
}

function resumirBraco(linhas: LinhaPainelPiloto[]): ResumoBraco | null {
  if (linhas.length === 0) return null;
  const base = periodo(linhas.filter((l) => l.mes_relativo < 0));
  const piloto = periodo(linhas.filter((l) => l.mes_relativo >= 1));
  const motivo = motivoDoPeriodo(base) ?? motivoDoPeriodo(piloto);
  return {
    membros: linhas[0].membros,
    noComparativo: linhas[0].membros_no_comparativo,
    aderiram: linhas[0].aderiram,
    registradosAposConvite: linhas[0].registrados_apos_convite,
    pedidos: serie(linhas, 'receita_pedidos'),
    servicosSc: serie(linhas, 'receita_servicos_sc'),
    margem: serieMargem(linhas, base, piloto, motivo),
    coberturaCmc: {
      base: base.itens > 0 && Number.isFinite(base.comCmc) ? base.comCmc / base.itens : null,
      piloto: piloto.itens > 0 && Number.isFinite(piloto.comCmc) ? piloto.comCmc / piloto.itens : null,
    },
    motivoMargem: motivo,
  };
}

function diferenca(a: Serie | undefined, b: Serie | undefined): number | null {
  return a?.variacao != null && b?.variacao != null ? a.variacao - b.variacao : null;
}

/**
 * `null` = ninguém no comparativo ainda (coorte vazia, ou ninguém com o mês +1 fechado — a tela distingue
 * pela coorte). Bloqueios de honestidade (Codex 2ª rodada): colisão de identidade suprime os dois deltas;
 * título SC sem cliente no período suprime o delta SC (o órfão pode ser de um membro — série parcial).
 */
export function resumirPainelPiloto(linhas: LinhaPainelPiloto[]): ResumoPainel | null {
  if (linhas.length === 0) return null;
  const oferta = resumirBraco(linhas.filter((l) => l.braco === 'oferta'));
  const controle = resumirBraco(linhas.filter((l) => l.braco === 'controle'));
  const colisoes = linhas[0].colisoes_identidade;
  const scSemCliente = linhas[0].sc_sem_cliente_valor;
  return {
    oferta,
    controle,
    horizonte: linhas[0].horizonte,
    diferencaPedidos: colisoes > 0 ? null : diferenca(oferta?.pedidos, controle?.pedidos),
    diferencaServicosSc:
      colisoes > 0 || scSemCliente > 0 ? null : diferenca(oferta?.servicosSc, controle?.servicosSc),
    diferencaMargem:
      colisoes > 0 || !margemConfiavel(oferta) || !margemConfiavel(controle)
        ? null
        : diferenca(oferta?.margem, controle?.margem),
    scSemClienteValor: scSemCliente,
    colisoesIdentidade: colisoes,
  };
}

export interface CoberturaExtrato {
  /** Meses-assinante FECHADOS em que o valor registrado alcançou a mensalidade contratada. */
  alcancou: number;
  /** Todos os meses-assinante fechados (denominador). */
  total: number;
}

/**
 * Spec §6 métrica secundária: % de extratos ≥ mensalidade. Mês sem benefício com valor registrado conta
 * no denominador e NÃO alcança (o extrato do cliente mostra "nenhum registrado" — é o que ele viu).
 * O mês corrente fica fora (ainda pode receber lançamento). `null` sem mês fechado.
 */
export function coberturaDoExtrato(linhas: PrimeExtratoMensal[], mesCorrente: string): CoberturaExtrato | null {
  const fechados = linhas.filter((l) => l.competencia < mesCorrente);
  if (fechados.length === 0) return null;
  const alcancou = fechados.filter(
    (l) => l.monetizado_total !== null && l.monetizado_total >= l.mensalidade_contratada,
  ).length;
  return { alcancou, total: fechados.length };
}

/** "+12,3%" / "−4,0%"; o sinal é explícito porque a leitura é de variação. */
export function formatVariacao(v: number): string {
  const pct = Math.abs(v * 100).toLocaleString('pt-BR', { minimumFractionDigits: 1, maximumFractionDigits: 1 });
  return v > 0 ? `+${pct}%` : v < 0 ? `−${pct}%` : `${pct}%`;
}

/** Diferença entre variações, em pontos percentuais: "+20,0 p.p.". */
export function formatPontos(v: number): string {
  return formatVariacao(v).replace('%', ' p.p.');
}
