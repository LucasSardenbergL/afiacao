// Trilha de aprovação canônica da Reposição: APROVAR = DISPARAR NA HORA.
//
// Único ponto que encapsula a sequência "aprovar e disparar" — antes inline no
// useDetalhesModal.aprovarMutation e divergente nos caminhos inline (PedidoRow do
// ciclo) e em lote (o antigo useCicloHoje), que só faziam UPDATE status='aprovado_aguardando_disparo'
// e ESPERAVAM o cron de corte (o operador achava que tinha disparado; o pedido ficava parado).
//
// Sequência:
//   1. RPC aprovar_pedido_com_condicao, ou aprovar_pedido_do_lote quando vem do lote (compara os itens e a condição vistos com os do pedido, flip de status + carimbo de quem aprovou).
//   2. Se a aprovação falha (erro de transporte OU { error } no jsonb de retorno) → curto-circuito,
//      NÃO dispara, retorna erro.
//   3. Invoca a edge disparar-pedidos-aprovados { empresa, pedido_id }.
//      Best-effort: a falha do disparo NÃO reverte a aprovação — o cron de corte (rede de
//      segurança) pega depois e o motor de retry */15 cobre falha transitória do portal.
//      Aprovar e disparar são estados distintos (codex).
//   4. Traduz a resposta da edge com interpretarRespostaDisparo (helper puro existente).
//
// Idempotência do disparo já é tratada upstream (cCodIntPed no Omie + claim do portal):
// re-disparar um pedido já disparado é seguro.
import { supabase as defaultClient } from '@/integrations/supabase/client';
import { logger } from '@/lib/logger';
import type { AjusteItem } from './salvar-ajustes-pedido';
import { interpretarRespostaDisparo, type RespostaDisparo } from './shared';
import type { PedidoItem } from './types';

export interface AprovarDispararParams {
  pedidoId: number;
  empresa: string;
  usuario: string;
  /** O que a pessoa viu na tela, já com os ajustes dela. O servidor recusa se o pedido mudou. */
  itensVistos: ItemVisto[];
  /** A condição que a pessoa viu. O servidor recusa se ela mudou ou se não está mais ativa no catálogo. */
  condicaoVista: { codigo: string | null; origem: string | null };
  /** Vem do lote: o servidor também recusa pedido em guardrail, que exige olhar individual. */
  lote?: boolean;
}

export type ItemVisto = {
  id: number;
  sku_codigo_omie: string;
  qtde_final: string | null;
  fator_embalagem_portal: string | null;
  preco_unitario: string | null;
};

const texto = (txt: string | null | undefined, n: number | null | undefined) => (txt !== undefined ? txt : n == null ? null : String(n));

/** Itens como a pessoa os conferiu: o texto exato do banco, trocado pelo ajuste onde ela ajustou. */
export function itensConferidos(
  itens: readonly (Pick<PedidoItem, 'id' | 'sku_codigo_omie' | 'qtde_final' | 'preco_unitario'> &
    Partial<Pick<PedidoItem, 'qtde_final_txt' | 'preco_unitario_txt' | 'fator_embalagem_portal_txt'>>)[],
  ajustes: readonly AjusteItem[],
): ItemVisto[] {
  return itens.map((i) => {
    const a = ajustes.find((x) => x.item_id === i.id);
    return {
      id: i.id,
      sku_codigo_omie: i.sku_codigo_omie,
      qtde_final: a ? String(a.qtde_final) : texto(i.qtde_final_txt, i.qtde_final),
      fator_embalagem_portal: i.fator_embalagem_portal_txt ?? null,
      preco_unitario: a?.preco_unitario !== undefined ? String(a.preco_unitario) : texto(i.preco_unitario_txt, i.preco_unitario),
    };
  });
}

export interface AprovarDispararResult {
  ok: boolean;
  tipo: 'success' | 'info' | 'warning' | 'error';
  mensagem: string;
  /** A resposta da aprovação se perdeu (rede, gateway): o servidor pode ter aprovado. */
  incerto?: true;
}

// Cliente mínimo injetável (testabilidade). O default é o supabase real.
type AprovarDispararClient = Pick<typeof defaultClient, 'rpc' | 'functions'>;

// Extrai um erro de negócio do jsonb retornado pelo RPC (Returns: Json).
// O RPC pode sinalizar falha de regra de negócio devolvendo { error: '...' } no payload,
// além do erro de transporte do PostgREST.
function erroDoJsonb(data: unknown): string | null {
  if (data && typeof data === 'object' && 'error' in data) {
    const e = (data as { error?: unknown }).error;
    if (e == null) return null;
    return typeof e === 'string' ? e : JSON.stringify(e);
  }
  return null;
}

// Traduz a recusa de negócio do RPC para o que o operador precisa fazer. O caso que importa é
// o pedido que SUMIU: o motor regera os pendentes (~2h, ou no "Recalcular" manual) e um modal
// aberto continua mostrando o id velho — "pedido não encontrado" cru não diz isso.
export function mensagemRecusaAprovacao(erro: string): string {
  if (/n[ãa]o encontrado/i.test(erro)) {
    return 'Este pedido não existe mais: o motor regerou a lista. Nada foi aprovado — feche e abra o pedido novo.';
  }
  const estado = /j[áa] est[áa] no estado (\S+)/i.exec(erro);
  if (estado) {
    return `Nada foi aprovado: o pedido já está em "${estado[1]}". Recarregue a lista.`;
  }
  return `Aprovação recusada: ${erro}`;
}

const ERRO_DO_BANCO = /^([0-9A-Z]{5}|PGRST\d+)$/;

export async function aprovarEDisparar(
  { pedidoId, empresa, usuario, itensVistos, condicaoVista, lote = false }: AprovarDispararParams,
  client: AprovarDispararClient = defaultClient,
): Promise<AprovarDispararResult> {
  // 1. Aprovação (flip de status). Falha aqui = não dispara.
  const { data: rpcData, error: rpcError } = await client.rpc(lote ? 'aprovar_pedido_do_lote' : 'aprovar_pedido_com_condicao', {
    p_pedido_id: pedidoId,
    p_usuario: usuario,
    p_itens_vistos: itensVistos,
    p_condicao_codigo: condicaoVista.codigo ?? '', // vazio = ausente: o servidor recusa
    p_condicao_origem: condicaoVista.origem as string, // o tipo gerado não aceita nulo; a função aceita e compara
  });
  if (rpcError) {
    logger.error('Erro ao aprovar pedido (RPC)', { error: rpcError, pedidoId });
    // SQLSTATE ou PGRST* = o banco respondeu e desfez a transação. Outro `code` (gateway) ou nenhum: a resposta se perdeu.
    return { ok: false, tipo: 'error', mensagem: `Erro ao aprovar: ${rpcError.message}`, ...(ERRO_DO_BANCO.test(rpcError.code ?? '') ? {} : { incerto: true as const }) };
  }
  const erroNegocio = erroDoJsonb(rpcData);
  if (erroNegocio) {
    logger.error('Aprovação recusada pela regra de negócio (jsonb error)', { erro: erroNegocio, pedidoId });
    return { ok: false, tipo: 'error', mensagem: mensagemRecusaAprovacao(erroNegocio) };
  }

  // 2. APROVAR = DISPARAR NA HORA. Best-effort: falha do disparo não reverte a aprovação.
  try {
    const { data: dd, error: de } = await client.functions.invoke('disparar-pedidos-aprovados', {
      body: { empresa, pedido_id: pedidoId },
    });
    if (de) throw de;
    const feedback = interpretarRespostaDisparo(dd as RespostaDisparo, pedidoId);
    // feedback.tone === 'info' ("nada a disparar") é DE PROPÓSITO um desfecho ok:true:
    // a aprovação valeu e re-disparar algo já enviado é idempotente (no-op seguro).
    // Só feedback.tone === 'error' (disparados:0 + falhas>0, ex.: rejeição do Omie) é
    // falha síncrona do disparo — propagada como { ok:true, tipo:'error' } (aprovado, mas o
    // envio falhou; o lote conta isso como erro, não como sucesso).
    return { ok: true, tipo: feedback.tone, mensagem: feedback.message };
  } catch (e) {
    logger.error('Pedido aprovado, mas o disparo imediato falhou', { error: e, pedidoId });
    return {
      ok: true,
      tipo: 'warning',
      mensagem:
        'Pedido aprovado, mas o envio não saiu agora — use "Disparar" na lista.',
    };
  }
}
