// src/lib/reposicao/embalagem-helpers.ts
// Decisão de embalagem econômica (QT/GL) — módulo puro (TDD).
// Spec: docs/superpowers/specs/2026-06-04-embalagem-economica-design.md
// Capital de carrego espelha compras-otimizador-helpers.ts (capitalExtra).

export type StatusPreco = 'ok' | 'stale' | 'falhou';

export interface OpcaoEmbalagem {
  sku_codigo_omie: string;
  fator_para_base: number;            // QT=1, GL=4
  preco: number | null;               // null = preço não informado
  preco_status: StatusPreco | null;
  lote_minimo?: number | null;        // v1: não usado na decisão (Fase 3)
  inativa?: boolean;                  // true = inativa no Omie: não dá para comprar, sai da conta
}

export interface ParamsEmbalagem {
  custo_capital_anual: number;        // decimal, ex.: 0.30
  limiar_minimo_economia_rs: number;  // piso p/ valer o overbuy
  demanda_base_diaria?: number | null;// p/ estimar escoamento do excedente
  estoque_base?: number | null;       // o que já há na prateleira, em unidade-base: sai ANTES da sobra (null = não lido)
}

export interface ItemCompra { sku_codigo_omie: string; qtd: number; }

/** Uma compra possível: só uma embalagem, ou galões + quartinhos no resto. */
interface PlanoCompra {
  itens: ItemCompra[];
  excedente_base: number;
  custo_direto: number;
  capital_carrego: number | null;
  credito_reposicao: number;
  custo_total_ajustado: number;
}

export interface AvaliacaoOpcao {
  sku_codigo_omie: string;
  custo_por_base: number;             // preco / fator
  qtd_embalagens: number;
  unidades_base_compradas: number;
  excedente_base: number;
  custo_direto: number;
  capital_carrego: number | null;     // null quando demanda ausente
  credito_reposicao: number;          // v1.1: sobra escoável valorizada ao melhor custo/base do grupo (0 sem demanda)
  custo_total_ajustado: number;
  preco_status: StatusPreco;
}

/** Dias até a sobra acabar: a compra vai para a prateleira, então antes dela saem o estoque atual E a necessidade. */
function diasEscoamento(excedente: number, giro: number, estoque: number | null | undefined, necessidade: number): number {
  return excedente > 0 ? (Math.max(0, estoque ?? 0) + necessidade + excedente) / giro : 0;
}

export function avaliarOpcao(
  necessidadeBase: number,
  opcao: OpcaoEmbalagem,
  params: ParamsEmbalagem,
  precoReposicaoPorBase?: number | null, // v1.1: menor custo/base do grupo (a compra futura que a sobra evita)
): AvaliacaoOpcao | null {
  if (opcao.preco == null || opcao.fator_para_base <= 0) return null;
  const fator = opcao.fator_para_base;
  const custo_por_base = opcao.preco / fator;
  const qtd_embalagens = Math.ceil(necessidadeBase / fator);
  const unidades_base_compradas = qtd_embalagens * fator;
  const excedente_base = unidades_base_compradas - necessidadeBase;
  const custo_direto = qtd_embalagens * opcao.preco;

  const d = params.demanda_base_diaria ?? 0;
  const temEscoamento = params.demanda_base_diaria != null && d > 0;
  let capital_carrego: number | null;
  if (temEscoamento) {
    const dias_escoa = diasEscoamento(excedente_base, d, params.estoque_base, necessidadeBase);
    capital_carrego = excedente_base * custo_por_base * params.custo_capital_anual * (dias_escoa / 365);
  } else {
    capital_carrego = null;
  }
  // v1.1 (spec §14): a sobra ESCOÁVEL antecipa a próxima compra — crédito ao melhor
  // custo/base do grupo, capado no custo/base da própria opção (invariante:
  // custo_total ≥ necessidade × custo_por_base, nunca negativo). Sem demanda/cm não
  // há evidência de escoamento → crédito 0 = comportamento conservador da v1.
  const credito_reposicao = temEscoamento && precoReposicaoPorBase != null && precoReposicaoPorBase > 0
    ? excedente_base * Math.min(precoReposicaoPorBase, custo_por_base)
    : 0;
  const custo_total_ajustado = custo_direto + (capital_carrego ?? 0) - credito_reposicao;

  return {
    sku_codigo_omie: opcao.sku_codigo_omie,
    custo_por_base,
    qtd_embalagens,
    unidades_base_compradas,
    excedente_base,
    custo_direto,
    capital_carrego,
    credito_reposicao,
    custo_total_ajustado,
    preco_status: opcao.preco_status ?? 'ok',
  };
}

type StatusDecisao = 'ok' | 'indisponivel' | 'marginal';

export interface DecisaoEmbalagem {
  status: StatusDecisao;
  recomendada: string | null;          // sku_codigo_omie quando a compra é de UMA embalagem; null na mistura
  compra: ItemCompra[];                // o que comprar (fonte da verdade; vazio se indisponível)
  custo_direto: number;                // R$ a pagar pela compra recomendada
  planos: PlanoCompra[];               // todas as compras comparadas, por custo total ajustado
  opcoes: AvaliacaoOpcao[];            // cada embalagem sozinha
  excedente_base: number;              // da opção recomendada
  capital_estimado: number | null;     // da opção recomendada
  dias_escoamento_sobra: number | null; // v1.1: tempo p/ a sobra da recomendada virar consumo (null sem sobra/demanda)
  economia_vs_alternativa: number;     // R$ entre a mais barata e a 2ª (>= 0)
  flags: string[];
}

export function escolherEmbalagemEconomica(input: {
  necessidade_base: number;
  opcoes: OpcaoEmbalagem[];
  params: ParamsEmbalagem;
}): DecisaoEmbalagem {
  const { necessidade_base, opcoes, params } = input;
  const flags: string[] = [];

  // necessidade_base inválida (0/negativa/não-finita) → sem decisão. [codex P2]
  if (!(necessidade_base > 0) || !Number.isFinite(necessidade_base)) {
    return {
      status: 'indisponivel', recomendada: null, compra: [], custo_direto: 0, planos: [], opcoes: [],
      excedente_base: 0, capital_estimado: null, dias_escoamento_sobra: null,
      economia_vs_alternativa: 0, flags: ['necessidade_invalida'],
    };
  }

  // Inativa no Omie não se compra: sai da indicação e também do preço de reposição da sobra (spec §14.4).
  const ativas = opcoes.filter((o) => !o.inativa);
  // Só preço informado + fator válido contam. Comparar exige 2 preços; se a inativa deixou uma só, ela basta.
  const minimo = ativas.length < opcoes.length ? Math.min(2, Math.max(1, ativas.length)) : 2;
  const validas = ativas.filter((o) => o.preco != null && o.fator_para_base > 0 && o.preco_status !== 'falhou');
  if (validas.length < minimo) {
    return {
      status: 'indisponivel', recomendada: null, compra: [], custo_direto: 0, planos: [], opcoes: [],
      excedente_base: 0, capital_estimado: null, dias_escoamento_sobra: null,
      economia_vs_alternativa: 0, flags: [ativas.length === 0 && opcoes.length > 0 ? 'todas_inativas' : 'preco_indisponivel'],
    };
  }

  if (validas.some((o) => o.preco_status === 'stale')) flags.push('preco_desatualizado');
  const temEscoamento = params.demanda_base_diaria != null && params.demanda_base_diaria > 0;
  if (!temEscoamento) flags.push('escoamento_nao_estimado');

  // v1.1: preço de reposição = melhor custo/base do grupo (a compra que a sobra evita).
  const precoReposicaoPorBase = Math.min(...validas.map((o) => (o.preco as number) / o.fator_para_base));

  // Ordena SEMPRE pelo custo total ajustado (custo direto + carrego − crédito). Sem giro não há carrego nem crédito,
  // então vence quem custa menos no caixa: a sobra não vale nada até haver evidência de que gira (spec §14.3, que
  // revoga o "menor custo por base" da §14.2: mandava comprar um galão de R$ 2.178 para usar 1 quartinho de R$ 566).
  const opcoesAval = validas
    .map((o) => avaliarOpcao(necessidade_base, o, params, precoReposicaoPorBase))
    .filter((a): a is AvaliacaoOpcao => a !== null)
    .sort((a, b) => a.custo_total_ajustado - b.custo_total_ajustado);

  const puros: PlanoCompra[] = opcoesAval.map((a) => ({
    itens: [{ sku_codigo_omie: a.sku_codigo_omie, qtd: a.qtd_embalagens }],
    excedente_base: a.excedente_base, custo_direto: a.custo_direto, capital_carrego: a.capital_carrego,
    credito_reposicao: a.credito_reposicao, custo_total_ajustado: a.custo_total_ajustado,
  }));
  const planos = [...puros, ...misturas(necessidade_base, validas, params, precoReposicaoPorBase)]
    .sort((a, b) => a.custo_total_ajustado - b.custo_total_ajustado || a.excedente_base - b.excedente_base);

  // Pagar mais no caixa para levar menos (ou o mesmo) nunca é recomendação, por mais que a sobra demore a girar.
  const pior = (a: PlanoCompra) =>
    planos.some((b) => b.custo_direto < a.custo_direto - 0.005 && b.excedente_base >= a.excedente_base);
  const viaveis = planos.filter((a) => !pior(a));

  const melhor = viaveis[0];
  let status: StatusDecisao = 'ok';
  let escolhido = melhor;

  // Guard de overbuy marginal (só com giro): se a melhor gera sobra e ganha da compra de MENOR sobra por menos que
  // o limiar, não vale. Menor sobra, e não sobra zero: com necessidade fracionária nenhuma casa exato. [codex P1]
  if (temEscoamento && melhor.excedente_base > 0) {
    const conservadora = viaveis.reduce((best, a) => (a.excedente_base < best.excedente_base ? a : best), melhor);
    if (
      conservadora !== melhor &&
      conservadora.custo_total_ajustado - melhor.custo_total_ajustado < params.limiar_minimo_economia_rs
    ) {
      status = 'marginal';
      escolhido = conservadora;
      flags.push('overbuy_marginal');
    } else {
      flags.push('overbuy_compensa');
    }
  }

  // Vantagem da escolhida sobre a melhor alternativa (clamp 0: no caso marginal a escolhida é a mais cara).
  const alternativa = planos.find((p) => p !== escolhido);
  const economia_vs_alternativa = alternativa
    ? Math.max(0, pior(alternativa)
      ? alternativa.custo_direto - escolhido.custo_direto
      : alternativa.custo_total_ajustado - escolhido.custo_total_ajustado)
    : 0;
  // Só é dinheiro de caixa quando a diferença é a dos custos diretos; senão embute carrego e sobra estimados.
  if (alternativa && Math.abs(economia_vs_alternativa - (alternativa.custo_direto - escolhido.custo_direto)) > 0.005) {
    flags.push('economia_estimada');
  }

  // v1.1: sobra da recomendada tratada como antecipação de compra (p/ a UI explicar).
  if (escolhido.excedente_base > 0 && escolhido.credito_reposicao > 0) flags.push('sobra_antecipa_compra');
  if (temEscoamento && params.estoque_base == null) flags.push('estoque_nao_lido');
  const dias_escoamento_sobra = escolhido.excedente_base > 0 && temEscoamento
    ? diasEscoamento(escolhido.excedente_base, params.demanda_base_diaria as number, params.estoque_base, necessidade_base)
    : null;

  return {
    status,
    recomendada: escolhido.itens.length === 1 ? escolhido.itens[0].sku_codigo_omie : null,
    compra: escolhido.itens,
    custo_direto: escolhido.custo_direto,
    planos,
    opcoes: opcoesAval,
    excedente_base: escolhido.excedente_base,
    capital_estimado: escolhido.capital_carrego,
    dias_escoamento_sobra,
    economia_vs_alternativa,
    flags,
  };
}

/** Para cada par: os maiores que cabem inteiros na necessidade + a embalagem menor no resto. */
function misturas(
  necessidade: number, validas: OpcaoEmbalagem[], params: ParamsEmbalagem, precoReposicaoPorBase: number,
): PlanoCompra[] {
  const planos: PlanoCompra[] = [];
  for (const maior of validas) {
    for (const menor of validas) {
      if (maior.fator_para_base <= menor.fator_para_base) continue;
      const qtdMaior = Math.floor(necessidade / maior.fator_para_base);
      const resto = necessidade - qtdMaior * maior.fator_para_base;
      if (qtdMaior === 0 || resto <= 0) continue; // cai em compra de uma embalagem só
      // Os galões desta mesma compra também saem antes da sobra do quartinho.
      const fila = { ...params, estoque_base: Math.max(0, params.estoque_base ?? 0) + necessidade - resto };
      const r = avaliarOpcao(resto, menor, fila, precoReposicaoPorBase);
      if (!r) continue;
      const custoMaior = qtdMaior * (maior.preco as number);
      planos.push({
        itens: [
          { sku_codigo_omie: maior.sku_codigo_omie, qtd: qtdMaior },
          { sku_codigo_omie: menor.sku_codigo_omie, qtd: r.qtd_embalagens },
        ],
        excedente_base: r.excedente_base,
        custo_direto: custoMaior + r.custo_direto,
        capital_carrego: r.capital_carrego,
        credito_reposicao: r.credito_reposicao,
        custo_total_ajustado: custoMaior + r.custo_total_ajustado,
      });
    }
  }
  return planos;
}

/** "1× WP02 GL + 1× WP02 QT" */
export function descreverCompra(itens: ItemCompra[], rotulo: (sku: string) => string): string {
  return itens.map((i) => `${i.qtd}× ${rotulo(i.sku_codigo_omie)}`).join(' + ');
}

/**
 * Unidades do Omie (litro, nos WP) por unidade-base (QT = 0,81 L). Mesmo critério de coerência do motor (`conv`): sem a
 * litragem do grupo INTEIRO, ou com u/fator diferente entre os membros, a unidade é desconhecida → null.
 */
export function litragemDaBase(membros: { fator_para_base: number; unidades_omie: number | null }[]): number | null {
  const porBase = membros.map((m) => (m.unidades_omie ?? NaN) / m.fator_para_base);
  const base = porBase[0];
  return porBase.every((b) => Number.isFinite(b) && b > 0 && Math.abs(b - base) < 1e-9) ? base : null;
}

/** O cálculo roda todo dia, mas só regrava SKU com venda em 90 dias; passou disso, o número é de outra época. */
const GIRO_VALIDADE_DIAS = 3;

export function giroEhAtual(calculado_em: string | null, agoraMs: number): boolean {
  return calculado_em != null && agoraMs - Date.parse(calculado_em) <= GIRO_VALIDADE_DIAS * 86_400_000;
}

/**
 * Giro diário do grupo em unidade-base. `sku_parametros.demanda_media_diaria` vem na unidade do Omie, não em embalagens.
 * Giro que o cálculo diário parou de atualizar não conta. Sem nenhum giro atual → null, nunca zero.
 */
export function giroEmUnidadeBase(
  membros: { fator_para_base: number; unidades_omie: number | null; demanda_omie: number | null; calculado_em: string | null }[],
  agoraMs: number,
): number | null {
  const base = litragemDaBase(membros);
  if (base == null) return null;
  const atuais = membros.filter((m) => m.demanda_omie != null && giroEhAtual(m.calculado_em, agoraMs));
  if (atuais.length === 0) return null;
  const giro = atuais.reduce((soma, m) => soma + Number(m.demanda_omie), 0) / base;
  return Number.isFinite(giro) && giro >= 0 ? giro : null;
}

/** Estoque físico do grupo em unidade-base. Falta a leitura de algum membro → null (não lido ≠ prateleira vazia). */
export function estoqueEmUnidadeBase(
  membros: { fator_para_base: number; unidades_omie: number | null; estoque_omie: number | null }[],
): number | null {
  const base = litragemDaBase(membros);
  if (base == null || membros.some((m) => m.estoque_omie == null)) return null;
  const total = membros.reduce((soma, m) => soma + Number(m.estoque_omie), 0) / base;
  return Number.isFinite(total) ? Math.max(0, total) : null;
}
