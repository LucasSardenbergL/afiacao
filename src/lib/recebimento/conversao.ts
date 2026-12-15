// Situação de CONVERSÃO de um item da NF-e na conferência (Recebimento Fase 1 · PR 1.1).
//
// A RPC `importar_nfe_recebimento` decide a quantidade esperada pela regra versionada SKU × fornecedor
// e grava `conversao_status` (db/2026-12-14-recebimento-conversao-versionada.sql). Fora de
// 'conhecida'/'mesma_unidade' a esperada é NULL — e a tela fazia `?? 0`, o que marcava o item como
// conferido na primeira unidade lida (Codex challenge 2026-12-14, P0.4). Daqui: item sem esperada
// NÃO é contável no app, e o banco recusa a contagem também (REC11). Itens importados antes do 1.1
// (`conversao_status` NULL) seguem como antes.

type ConversaoStatus =
  | 'conhecida'
  | 'mesma_unidade'
  | 'desconhecida'
  | 'divergente'
  | 'fracionada'
  | 'nao_movimenta';

export interface ItemConversao {
  conversao_status?: string | null;
  quantidade_esperada: number | null;
  quantidade_nfe: number | null;
  unidade_nfe: string | null;
  unidade_estoque: string | null;
}

export interface SituacaoConversao {
  /** Pode ser contado no app: tem quantidade esperada positiva E uma decisão que a autoriza. */
  contavel: boolean;
  /** Esperada a exibir; `null` = desconhecida (nunca 0). */
  esperada: number | null;
  /** Badge do item; `null` = nada a avisar. */
  badge: string | null;
  /** Linha de apoio ("NF: 54 L = 3 UN"); `null` = sem conversão a explicar. */
  detalhe: string | null;
}

const BADGE: Record<Exclude<ConversaoStatus, 'conhecida' | 'mesma_unidade'>, string> = {
  desconhecida: 'Conversão desconhecida',
  divergente: 'Conversão divergente do Omie',
  fracionada: 'Conversão não fecha em unidades',
  nao_movimenta: 'Não movimenta estoque',
};

function esperadaPositiva(v: number | null): number | null {
  return typeof v === 'number' && Number.isFinite(v) && v > 0 ? v : null;
}

export function situacaoConversao(item: ItemConversao): SituacaoConversao {
  const esperada = esperadaPositiva(item.quantidade_esperada);
  const status = item.conversao_status ?? null;

  if (status === null) {
    // Legado (pré-1.1): comportamento anterior, sem afirmar nada sobre a conversão.
    return { contavel: esperada !== null, esperada, badge: esperada === null ? BADGE.desconhecida : null, detalhe: null };
  }
  if ((status === 'conhecida' || status === 'mesma_unidade') && esperada !== null) {
    const detalhe = status === 'conhecida' && item.quantidade_nfe != null && item.unidade_nfe && item.unidade_estoque
      ? `NF: ${item.quantidade_nfe} ${item.unidade_nfe} = ${esperada} ${item.unidade_estoque}`
      : null;
    return { contavel: true, esperada, badge: null, detalhe };
  }
  const badge = status in BADGE ? BADGE[status as keyof typeof BADGE] : BADGE.desconhecida;
  const detalhe = item.quantidade_nfe != null && item.unidade_nfe ? `NF: ${item.quantidade_nfe} ${item.unidade_nfe}` : null;
  return { contavel: false, esperada: null, badge, detalhe };
}
