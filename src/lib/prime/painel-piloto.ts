// Painel do piloto Prime (spec 2026-07-09 §6/§7, PR-5). Puro: recebe as linhas de `prime_painel_piloto()`
// e o extrato dos assinantes, e decide o que a tela afirma. Money-path: sem base, sem controle ou sem mês
// fechado de piloto, a resposta é `null` com o motivo — nunca um "0%" que pareça medido.
import type { PrimeExtratoMensal } from '@/types/prime';

export type GrupoPiloto = 'assinante' | 'controle';

export interface LinhaPainelPiloto {
  grupo: GrupoPiloto;
  competencia: string;
  inicio_piloto: string;
  clientes: number;
  clientes_com_receita: number;
  receita_pedidos: number;
  receita_servicos_sc: number;
  receita_total: number;
  receita_media_por_cliente: number;
  controle_contaminado: number;
}

/** Régua externa do spec §6 (case B2B distribuidor): inscritos +25% vs não-inscritos +5%. */
export const REGUA_EXTERNA = { assinante: 0.25, controle: 0.05 } as const;

export interface ResumoGrupo {
  clientes: number;
  /** Média mensal por cliente nos meses ANTES do mês de início do piloto (a base). */
  mediaBase: number | null;
  /** Média mensal por cliente nos meses FECHADOS desde o mês de início (o mês corrente fica fora). */
  mediaPiloto: number | null;
  /** mediaPiloto / mediaBase − 1; null sem base positiva ou sem mês de piloto fechado. */
  variacao: number | null;
}

export interface ResumoPainel {
  inicioPiloto: string;
  mesesBase: number;
  mesesPilotoFechados: number;
  assinante: ResumoGrupo;
  /** `null` = não há grupo controle (ninguém escolhido, ou todos viraram assinantes). */
  controle: ResumoGrupo | null;
  /** Variação do assinante − variação do controle, em pontos; null se faltar qualquer lado. */
  diferencaEmPontos: number | null;
  controleContaminado: number;
}

function mesDe(data: string): string {
  return `${data.slice(0, 7)}-01`;
}

function media(valores: number[]): number | null {
  if (valores.length === 0) return null;
  return valores.reduce((a, b) => a + b, 0) / valores.length;
}

function resumirGrupo(linhas: LinhaPainelPiloto[], mesInicio: string, mesCorrente: string): ResumoGrupo | null {
  if (linhas.length === 0) return null;
  const clientes = linhas[0].clientes;
  if (clientes === 0) return null;
  const base = linhas.filter((l) => l.competencia < mesInicio).map((l) => l.receita_media_por_cliente);
  const piloto = linhas
    .filter((l) => l.competencia >= mesInicio && l.competencia < mesCorrente)
    .map((l) => l.receita_media_por_cliente);
  const mediaBase = media(base);
  const mediaPiloto = media(piloto);
  const variacao =
    mediaBase !== null && mediaBase > 0 && mediaPiloto !== null ? mediaPiloto / mediaBase - 1 : null;
  return { clientes, mediaBase, mediaPiloto, variacao };
}

/**
 * `null` = o piloto não começou (a função devolve zero linhas sem assinatura nenhuma).
 * `mesCorrente` ("YYYY-MM-01", fuso SP) é parâmetro para o teste não depender do relógio.
 */
export function resumirPainelPiloto(linhas: LinhaPainelPiloto[], mesCorrente: string): ResumoPainel | null {
  if (linhas.length === 0) return null;
  const inicioPiloto = linhas[0].inicio_piloto;
  const mesInicio = mesDe(inicioPiloto);
  const doGrupo = (g: GrupoPiloto) =>
    linhas.filter((l) => l.grupo === g).sort((a, b) => (a.competencia < b.competencia ? -1 : 1));
  const assinante = resumirGrupo(doGrupo('assinante'), mesInicio, mesCorrente);
  if (!assinante) return null;
  const controle = resumirGrupo(doGrupo('controle'), mesInicio, mesCorrente);
  const meses = new Set(linhas.map((l) => l.competencia));
  const diferencaEmPontos =
    assinante.variacao !== null && controle?.variacao != null ? assinante.variacao - controle.variacao : null;
  return {
    inicioPiloto,
    mesesBase: [...meses].filter((m) => m < mesInicio).length,
    mesesPilotoFechados: [...meses].filter((m) => m >= mesInicio && m < mesCorrente).length,
    assinante,
    controle,
    diferencaEmPontos,
    controleContaminado: linhas[0].controle_contaminado,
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
  const pct = (v * 100).toLocaleString('pt-BR', { minimumFractionDigits: 1, maximumFractionDigits: 1 });
  return v > 0 ? `+${pct}%` : v < 0 ? `−${pct.replace('-', '')}%` : `${pct}%`;
}
