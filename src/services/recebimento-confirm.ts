import { supabase } from '@/integrations/supabase/client';
import type { TablesInsert, TablesUpdate } from '@/integrations/supabase/types';

export interface ConfirmUnitVars {
  nfeId: string;
  itemId: string;
  userId: string | null;
  /** `null` = unidade contada SEM lote (1.5: lote opcional por categoria) — nenhuma linha de lote. */
  loteNumero: string | null;
  loteFabricacao: string | null;
  loteValidade: string | null;
  metodoLeitura: string;
  newConferida: number;
  newStatusItem: string; // 'em_conferencia' | 'conferido'
  updateNfeStatusToEmConferencia: boolean; // true se NFE era 'pendente'
}

/**
 * Encapsula as 3-4 mutations de `handleConfirmUnit` numa única operação
 * idempotente o suficiente pra processar offline-then-online.
 *
 * Notas de idempotência:
 * - INSERT de nfe_lotes_escaneados pode duplicar se rodar 2x (sem unique constraint
 *   conhecido nas escaneamentos). Aceita pq UPDATEs subsequentes da fila refazem
 *   counts; conflict é detectável visualmente pelo conferente.
 * - UPDATE de quantidade_conferida usa valor absoluto (newConferida), então rodar
 *   2x com mesmo valor não duplica contagem.
 * - UPDATE de status_item idem (absoluto).
 * - UPDATE de nfe_recebimentos status só roda se ainda era 'pendente' — idempotente.
 *
 * O lote NÃO leva a NF-e: `nfe_lotes_escaneados` não tem essa coluna — o lote liga ao item
 * (`nfe_recebimento_item_id`) e o item à NF-e. O insert levava `nfe_recebimento_id` e o
 * PostgREST respondia PGRST204 em TODA unidade confirmada; o typecheck não via porque o
 * `insert` do postgrest-js é genérico (`Row extends Insert`) e aceita coluna a mais calado.
 * Os `satisfies` abaixo devolvem essa checagem. `nfeId` segue nas vars (contrato da fila
 * offline) porque a promoção da NF-e a 'em_conferencia' precisa dele.
 *
 * `cliente`: no flush offline, o cliente VINCULADO ao token do dono do item (ver useOfflineFlush).
 */
export async function confirmUnit(vars: ConfirmUnitVars, cliente: typeof supabase = supabase): Promise<{ ok: true }> {
  // ORDEM: lote ANTES do item. Se o INSERT do lote falhar, a unidade NÃO conta — contar a unidade e
  // perder o lote (produto que controla lote) é pior que um lote sem contagem (Codex re-verificação
  // 1.5 P1). `nfe_lotes_escaneados` não tem policy de DELETE, então não há compensação: item e lote
  // atômicos numa RPC ficam para a finalização transacional (1.3).
  // Lote opcional (1.5): sem número, nada a gravar — `numero_lote` é NOT NULL e a linha seria lixo.
  // Item da fila offline gravado antes do 1.5 sempre traz lote: segue o caminho antigo.
  const loteNumero = vars.loteNumero?.trim() ?? '';
  if (loteNumero !== '') {
    const { error: e1 } = await cliente
      .from('nfe_lotes_escaneados')
      .insert({
        nfe_recebimento_item_id: vars.itemId,
        numero_lote: loteNumero,
        data_fabricacao: vars.loteFabricacao,
        data_validade: vars.loteValidade,
        metodo_leitura: vars.metodoLeitura,
        escaneado_por: vars.userId,
      } satisfies TablesInsert<'nfe_lotes_escaneados'>);
    if (e1) throw e1;
  }

  // Exatamente 1 linha, presa à NF (1.5, review): UPDATE que não casa nada volta `error: null` no
  // PostgREST — a unidade "confirmada" sumia calada (item de outra NF-e, item apagado, RLS).
  const { data: itensAtualizados, error: e2 } = await cliente
    .from('nfe_recebimento_itens')
    .update({
      quantidade_conferida: vars.newConferida,
      status_item: vars.newStatusItem,
    } satisfies TablesUpdate<'nfe_recebimento_itens'>)
    .eq('id', vars.itemId)
    .eq('nfe_recebimento_id', vars.nfeId)
    .select('id');
  if (e2) throw e2;
  const linhas = itensAtualizados?.length ?? 0;
  if (linhas !== 1) {
    throw new Error(
      `item ${vars.itemId} não encontrado na NF-e ${vars.nfeId} (${linhas} linhas atualizadas) — a unidade NÃO foi contada`,
    );
  }

  if (vars.updateNfeStatusToEmConferencia) {
    // Só promove quem ainda está 'pendente': a flag foi calculada na tela (ou na fila offline,
    // horas antes) e a NF-e pode já ter andado (conferido, efetivada). 0 linhas aqui é o normal.
    const { error: e3 } = await cliente
      .from('nfe_recebimentos')
      .update({ status: 'em_conferencia' } satisfies TablesUpdate<'nfe_recebimentos'>)
      .eq('id', vars.nfeId)
      .eq('status', 'pendente');
    if (e3) throw e3;
  }

  return { ok: true };
}
