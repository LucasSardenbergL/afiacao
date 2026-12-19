import { supabase } from '@/integrations/supabase/client';
import type { TablesUpdate } from '@/integrations/supabase/types';

export interface ReportDivergenciaVars {
  itemId: string;
  nfeId: string;
  /**
   * Texto do conferente, gravado em `observacao_divergencia`. O NOME deste campo é contrato da
   * fila persistida (`offline_queue_v1` guarda as vars em JSON): renomeá-lo deixaria órfão o que
   * já estiver enfileirado.
   */
  observacao: string;
}

/**
 * Encapsula as 2 mutations de `handleReportDivergencia` numa operação
 * idempotente o suficiente pra processar offline-then-online.
 *
 * Notas de idempotência:
 * - UPDATE de status_item + observacao_divergencia usa valor absoluto, rodar 2x não causa
 *   efeito colateral.
 * - UPDATE de status do NF-e idem (valor absoluto 'divergencia').
 *
 * `satisfies TablesUpdate<…>`: o `update` do postgrest-js é genérico (`Row extends Update`), e
 * literal com ao menos UMA coluna válida passa no typecheck carregando coluna inexistente — foi
 * assim que `observacao` (a tabela só tem `observacao_divergencia`) virou PGRST204 em runtime.
 * O `satisfies` devolve a checagem de propriedade excedente.
 *
 * `cliente`: no flush offline, o cliente VINCULADO ao token do dono do item (ver useOfflineFlush).
 */
export async function reportDivergencia(vars: ReportDivergenciaVars, cliente: typeof supabase = supabase): Promise<{ ok: true }> {
  // Exatamente 1 linha em cada UPDATE (1.7, challenge do Codex P0): com a RLS por armazém, a recusa
  // chega como UPDATE de 0 linhas e `error: null` — a divergência "registrada" sumia calada. O item
  // fica preso à NF (mesmo filtro do recebimento-confirm).
  const { data: itens, error: e1 } = await cliente
    .from('nfe_recebimento_itens')
    .update({
      status_item: 'divergencia',
      observacao_divergencia: vars.observacao,
    } satisfies TablesUpdate<'nfe_recebimento_itens'>)
    .eq('id', vars.itemId)
    .eq('nfe_recebimento_id', vars.nfeId)
    .select('id');
  if (e1) throw e1;
  const linhasItem = itens?.length ?? 0;
  if (linhasItem !== 1) {
    throw new Error(
      `item ${vars.itemId} não encontrado na NF-e ${vars.nfeId} ou sem permissão (${linhasItem} linhas atualizadas) — a divergência NÃO foi registrada`,
    );
  }

  const { data: nfs, error: e2 } = await cliente
    .from('nfe_recebimentos')
    .update({ status: 'divergencia' } satisfies TablesUpdate<'nfe_recebimentos'>)
    .eq('id', vars.nfeId)
    .select('id');
  if (e2) throw e2;
  const linhasNf = nfs?.length ?? 0;
  if (linhasNf !== 1) {
    // O item já ficou em divergência; a NF não. Dois UPDATEs fora de transação (follow-up: RPC única).
    throw new Error(
      `NF-e ${vars.nfeId} não encontrada ou sem permissão (${linhasNf} linhas atualizadas) — o item ficou em divergência, a NF-e não`,
    );
  }

  return { ok: true };
}
