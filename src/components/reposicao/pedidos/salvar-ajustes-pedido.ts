// "Salvar ajustes" do modal de detalhes — UMA chamada à RPC transacional
// `salvar_ajustes_pedido_sugerido` (migration 20261220230000).
//
// Antes: N UPDATEs de item pelo PostgREST + 1 UPDATE do valor_total do cabeçalho. Uma falha no meio
// (CAS perdido no 3º item, rede, RLS) deixava o pedido MEIO alterado — e o "Aprovar e disparar", que
// salva antes de disparar, seguia com o retrato torto (revisão Codex, Alto). Agora a RPC trava o
// pedido, confere a quantidade vista de CADA item (compare-and-set) e grava itens + total juntos, ou
// nada. valor_linha e valor_total saem do servidor.
import { supabase as defaultClient } from '@/integrations/supabase/client';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import type { Json } from '@/integrations/supabase/types';
import { montarUpdateItem } from './preco-edit';
import type { PedidoItem } from './types';

export interface AjusteItem {
  item_id: number;
  /** qtde_final que o modal LEU (null = estava null). A RPC só grava se o banco ainda tiver isto. */
  qtde_esperada: number | null;
  qtde_final: number;
  preco_unitario?: number;
}

type ItemBase = Pick<PedidoItem, 'id' | 'qtde_final' | 'qtde_sugerida' | 'preco_unitario' | 'fator_embalagem_portal'>;

/** Item editado que não está mais no pedido carregado. */
export class ItemEditadoSumiu extends Error {
  constructor(readonly itemIds: readonly number[]) {
    super(`Item editado não está mais no pedido (${itemIds.join(', ')}) — nada foi salvo; recarregue e confira.`);
    this.name = 'ItemEditadoSumiu';
  }
}

/**
 * Monta o payload: um ajuste por item com edição de quantidade OU de preço. Item editado que sumiu
 * do pedido carregado LANÇA: gravar só o resto e dizer "salvo" liberava o disparo com o pedido
 * diferente do conferido (Codex P1-4). A quantidade gravada é a MESMA canônica (múltiplo da
 * embalagem) que `montarUpdateItem` sempre gravou e que a tela exibe.
 */
export function montarAjustes(
  itens: readonly ItemBase[],
  edits: Readonly<Record<number, number>>,
  precoEdits: Readonly<Record<number, number>>,
): AjusteItem[] {
  const ids = new Set<number>([...Object.keys(edits).map(Number), ...Object.keys(precoEdits).map(Number)]);
  const ajustes: AjusteItem[] = [];
  const sumiram: number[] = [];
  for (const id of ids) {
    const item = itens.find((i) => i.id === id);
    if (!item) {
      sumiram.push(id);
      continue;
    }
    const u = montarUpdateItem(item, edits[id], precoEdits[id]);
    const a: AjusteItem = { item_id: id, qtde_esperada: item.qtde_final, qtde_final: u.qtde_final };
    if (u.preco_unitario !== undefined) a.preco_unitario = u.preco_unitario;
    ajustes.push(a);
  }
  if (sumiram.length > 0) throw new ItemEditadoSumiu(sumiram);
  return ajustes;
}

/** Tira de `atual` só as edições que foram gravadas com o MESMO valor (edição feita durante a gravação fica). */
export function semOsGravados(
  atual: Readonly<Record<number, number>>,
  gravados: Readonly<Record<number, number>>,
): Record<number, number> {
  const next: Record<number, number> = {};
  for (const [k, v] of Object.entries(atual)) {
    const id = Number(k);
    if (!(id in gravados) || gravados[id] !== v) next[id] = v;
  }
  return next;
}

/** Recusa da RPC: `codigo` estável para a tela decidir (p.ex. recarregar os itens no conflito). */
export class AjusteRecusado extends Error {
  constructor(
    message: string,
    readonly codigo: string,
    readonly itensEmConflito: readonly number[] = [],
  ) {
    super(message);
    this.name = 'AjusteRecusado';
  }
}

type SalvarClient = Pick<typeof defaultClient, 'rpc'>;

export interface ResultadoSalvarAjustes {
  itensGravados: number;
  /** null se a RPC não devolveu número (ausente ≠ zero). */
  valorTotal: number | null;
}

/** Lança em qualquer desfecho que não seja `ok: true` confirmado pela RPC. */
export async function salvarAjustesDoPedido(
  pedidoId: number,
  ajustes: readonly AjusteItem[],
  client: SalvarClient = defaultClient,
): Promise<ResultadoSalvarAjustes> {
  const { data, error } = await client.rpc('salvar_ajustes_pedido_sugerido', {
    p_pedido_id: pedidoId,
    p_ajustes: ajustes as unknown as Json,
  });
  if (error) throw new Error(mensagemDeErro(error) ?? 'erro sem mensagem');

  const r = (data && typeof data === 'object' && !Array.isArray(data) ? data : null) as Record<string, unknown> | null;
  if (r && 'error' in r) {
    const msg = typeof r.error === 'string' && r.error.length > 0 ? r.error : 'os ajustes foram recusados pelo servidor';
    const codigo = typeof r.codigo === 'string' ? r.codigo : 'recusado';
    const itens = Array.isArray(r.itens) ? r.itens.filter((x): x is number => typeof x === 'number') : [];
    throw new AjusteRecusado(msg, codigo, itens);
  }
  if (!r || r.ok !== true) throw new Error('resposta inesperada da RPC (sem ok)');
  // A RPC grava tudo ou nada; contagem diferente da enviada é contrato quebrado — não dá para dizer "salvo".
  if (r.itens_gravados !== ajustes.length) {
    throw new Error(`resposta inesperada da RPC (gravou ${String(r.itens_gravados)} de ${ajustes.length} itens) — recarregue e confira`);
  }
  return {
    itensGravados: ajustes.length,
    valorTotal: typeof r.valor_total === 'number' ? r.valor_total : null,
  };
}
