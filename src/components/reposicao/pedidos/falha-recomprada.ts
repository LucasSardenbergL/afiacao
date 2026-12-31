// Pedido em `falha_envio` cujos itens já estão em pedido mais novo: reenviar compraria em dobro. A regra é a RPC
// `reposicao_falha_recomprada`, a mesma da edge de disparo — que recusa de qualquer jeito; aqui a tela avisa ANTES.
import { useMemo } from 'react';
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { fetchAllPages } from '@/lib/postgrest';

export interface Recompra {
  pedidosNovos: number[];
  skus: string[];
}

type Client = Pick<typeof supabase, 'rpc'>;

/** Só os pedidos TRAVADOS, por id. Lança se a leitura falhar ou se um pedido perguntado não vier na resposta. */
export async function lerRecompradas(ids: readonly number[], client: Client = supabase): Promise<Record<number, Recompra>> {
  if (ids.length === 0) return {};
  const linhas = await fetchAllPages(
    (de, ate) => client.rpc('reposicao_falha_recomprada', { p_pedido_ids: [...ids] }).order('pedido_id').range(de, ate),
    'reposicao_falha_recomprada',
  );
  const r: Record<number, Recompra> = {};
  for (const id of ids) {
    const l = linhas.find((x) => Number(x.pedido_id) === id);
    if (typeof l?.bloqueado !== 'boolean') throw new Error(`não consegui conferir se o pedido #${id} já foi recomprado`);
    if (l.bloqueado) r[id] = { pedidosNovos: l.pedidos_novos.map(Number), skus: l.skus };
  }
  return r;
}

export function textoRecomprado(r: Pick<Recompra, 'pedidosNovos'>): string {
  const n = r.pedidosNovos.map((x) => `#${x}`).join(', ');
  return r.pedidosNovos.length > 1 ? `Já recomprado nos pedidos ${n}` : `Já recomprado no pedido ${n || 'mais novo'}`;
}

/** Recomprado, mas um disparo anterior ficou sem desfecho: a edge só consulta o Omie, e o banco recusa o cancelamento. */
export const AVISO_DISPARO_PENDENTE =
  'Um disparo anterior ficou sem resposta e o Omie pode ter este pedido. "Conferir no Omie" só consulta: se existir, registra; se não existir, libera o cancelamento; nunca cria outro';

/** Falha com disparo sem desfecho e ainda não recomprada: o banco segura a compra do item até conferir ou re-disparar. */
export const AVISO_SEM_DESFECHO =
  'O Omie pode ter recebido este pedido e a resposta se perdeu. Até isso ser resolvido, os itens não entram em compra nova. "Conferir no Omie" só consulta; "Re-disparar" não duplica, porque o código do pedido é o mesmo';

// Mesma régua de reposicao_skus_em_envio: com ou sem protocolo do portal, o item está segurado.
export const semDesfecho = (p: { status: string; disparo_claim_em?: string | null }): boolean =>
  p.status === 'falha_envio' && !!p.disparo_claim_em;

/** A execução morreu depois de reivindicar o disparo: o pedido segue aprovado e o banco segura os itens. 15 min = run em voo. */
export const aprovadoSemDesfecho = (p: { status: string; disparo_claim_em?: string | null; disparo_claim_ultimo_em?: string | null }, agora = Date.now()): boolean =>
  p.status === 'aprovado_aguardando_disparo' && !!p.disparo_claim_em && agora - Date.parse(p.disparo_claim_ultimo_em ?? p.disparo_claim_em) > 15 * 60_000;

export const AVISO_APROVADO_SEM_DESFECHO =
  'O disparo deste pedido foi interrompido e o Omie pode ter recebido. Até isso ser resolvido, os itens não entram em compra nova. Dispare de novo: não duplica, porque o código do pedido é o mesmo';

/** Com protocolo, a fábrica já tem o pedido: a negativa do Omie não encerra nada, e a saída é re-disparar. */
export const AVISO_SEM_DESFECHO_COM_PROTOCOLO =
  'O portal já tem este pedido, mas o registro no Omie ficou sem resposta. Até isso ser resolvido, os itens não entram em compra nova. "Re-disparar" registra no Omie e não duplica, porque o código do pedido é o mesmo';

/** Travas dos pedidos em falha das listas da tela. A chave fica sob 'pedidos-ciclo': toda ação da tela a invalida. */
export function useFalhasRecompradas(pedidos: readonly { id: number; status: string }[]): Record<number, Recompra> {
  const ids = useMemo(
    () => [...new Set(pedidos.filter((p) => p.status === 'falha_envio').map((p) => p.id))].sort((a, b) => a - b),
    [pedidos],
  );
  const { data } = useQuery({
    queryKey: ['pedidos-ciclo', 'falha-recomprada', ids],
    queryFn: () => lerRecompradas(ids),
    enabled: ids.length > 0,
    refetchInterval: 60_000,
  });
  return data ?? SEM_TRAVA;
}
const SEM_TRAVA: Record<number, Recompra> = {};
