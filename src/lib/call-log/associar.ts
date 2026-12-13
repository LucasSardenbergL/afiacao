// src/lib/call-log/associar.ts
import { supabase } from '@/integrations/supabase/client';
import { mensagemDeErro } from '@/lib/erro-mensagem';

export type ResultadoAssociar = { ok: true; linhas: number } | { ok: false; codigo: string; mensagem: string };

/**
 * "Associar a cliente" (Fase 3, D4): grava `customer_user_id` nas ligações da PRÓPRIA vendedora.
 *
 * - Com `phone_normalized`: todas as linhas SEM dono desse número (o histórico inteiro do número passa a
 *   dizer quem é). Sem número: só a linha.
 * - Nunca sobrescreve linha que já tem dono (`is null`): corrigir dono existente não é este fluxo.
 * - Não atravessa prospects (Fase 3.5, parecer Codex): só alcança linhas do MESMO prospect da linha escolhida
 *   (prospect que vira cliente) ou, se ela não tem prospect, linhas sem prospect. Telefone reciclado ou PABX
 *   compartilhado não leva conversas de OUTRO prospect para o cliente.
 * - A RLS (`call_log own update`) recusa em SILÊNCIO — UPDATE fora do alcance devolve 0 linhas sem erro.
 *   Por isso o `.select('id')` conta: 0 linhas é falha, nunca sucesso.
 */
export async function associarLigacaoACliente(args: {
  farmerId: string;
  callId: string;
  phoneNormalized: string | null;
  customerUserId: string;
  /** prospect_id da linha escolhida (null = sem prospect). */
  prospectId: string | null;
}): Promise<ResultadoAssociar> {
  try {
    let q = supabase.from('call_log')
      .update({ customer_user_id: args.customerUserId })
      .eq('farmer_id', args.farmerId)
      .is('customer_user_id', null);
    q = args.phoneNormalized ? q.eq('phone_normalized', args.phoneNormalized) : q.eq('id', args.callId);
    q = args.prospectId ? q.eq('prospect_id', args.prospectId) : q.is('prospect_id', null);
    const { data, error } = await q.select('id');
    if (error) return { ok: false, codigo: error.code ?? 'erro', mensagem: error.message };
    const linhas = (data ?? []).length;
    if (linhas === 0) {
      return { ok: false, codigo: 'nenhuma_linha', mensagem: 'Nenhuma ligação foi atualizada (sem permissão ou já associada).' };
    }
    return { ok: true, linhas };
  } catch (e) {
    return { ok: false, codigo: 'excecao', mensagem: mensagemDeErro(e) ?? 'erro inesperado' };
  }
}
