// 2.2 · PR-B3 — as 3 leituras/escritas do front no recibo por conta. Nenhuma é chamada com o gate desligado.
import type { Json } from '@/integrations/supabase/types';

import type { SubmitClient } from '../types';
import { lerRecibo, lerRespostaPreparo, type ReciboLido, type RespostaPreparo } from './estado';
import type { ContaRecibo, LinhaReciboEnvio } from './linhas';

/** O rascunho no servidor deste checkout. A chave do comando é o `checkoutId` do envelope: o mesmo clique (e o reenvio
 *  do mesmo checkout) cai SEMPRE no mesmo rascunho (`decisao: criado` devolve o existente), e o id do rascunho passa a
 *  ser o `checkout_id` dos PVs e o `order_id` da OS.
 *  B4a (P1-4): o checkout que já gerou documento pelo caminho LEGADO devolve `legado` e nenhum rascunho nasce; quem
 *  chama segue no legado com o MESMO checkout (a `sales_orders` dele é achada por `pedido_por_checkout`). Sem isto, o
 *  reenvio de um envelope começado antes da virada criaria um 2º documento com outra chave. */
export async function abrirRascunhoDoCheckout(
  supabase: SubmitClient,
  titularUserId: string,
  checkoutId: string,
): Promise<{ ok: true; legado: false; rascunhoId: string } | { ok: true; legado: true } | { ok: false; mensagem: string }> {
  const { data, error } = await supabase.rpc('abrir_ou_retomar_rascunho', {
    p_titular: titularUserId, p_novo: true, p_chave_comando: checkoutId,
  });
  if (error) return { ok: false, mensagem: `Não consegui abrir o pedido no servidor (${error.code ?? 'sem código'}: ${error.message}). Nada foi enviado.` };
  const d = (data ?? null) as { decisao?: unknown; rascunho_id?: unknown } | null;
  if (d?.decisao === 'legado' && (d.rascunho_id === null || d.rascunho_id === undefined)) return { ok: true, legado: true };
  if (d?.decisao === 'indeterminado' && (d as { motivo?: unknown }).motivo === 'checkout_legado_e_rascunho') {
    return { ok: false, mensagem: 'Este pedido já foi enviado por dois caminhos (uma aba antiga e esta). Nada foi enviado agora: confira no Omie o que já existe antes de enviar de novo.' };
  }
  if (!d || d.decisao !== 'criado' || typeof d.rascunho_id !== 'string' || d.rascunho_id === '') {
    return { ok: false, mensagem: `O servidor não devolveu o pedido deste checkout (decisão ${String(d?.decisao ?? 'ausente')}). Nada foi enviado.` };
  }
  return { ok: true, legado: false, rascunhoId: d.rascunho_id };
}

export async function prepararEnvioDaConta(
  supabase: SubmitClient,
  args: {
    rascunhoId: string;
    account: ContaRecibo;
    contas: ContaRecibo[];
    linhas: LinhaReciboEnvio[];
    salesOrderId?: string | null;
    condicoes: Record<string, string | null>;
  },
): Promise<{ ok: true; resposta: RespostaPreparo | null } | { ok: false; mensagem: string }> {
  const { data, error } = await supabase.rpc('preparar_envio', {
    p_rascunho_id: args.rascunhoId,
    p_account: args.account,
    p_contas: args.contas,
    p_linhas: args.linhas as unknown as Json,
    ...(args.salesOrderId ? { p_sales_order_id: args.salesOrderId } : {}),
    p_condicoes: args.condicoes as unknown as Json,
  });
  if (error) return { ok: false, mensagem: `Não consegui preparar o envio (${error.code ?? 'sem código'}: ${error.message}). Nada foi enviado.` };
  return { ok: true, resposta: lerRespostaPreparo(data) };
}

/** Relê o recibo (staff lê `pedido_recibo_conta`). Falha ou ilegível → `null`: o chamador trata como pendente. */
export async function relerRecibo(supabase: SubmitClient, reciboId: string): Promise<ReciboLido | null> {
  try {
    const { data, error } = await supabase
      .from('pedido_recibo_conta')
      .select('id, account, estado, erp_id, erp_numero, valor_observado, total_enviado, total_completo, confirmada_em')
      .eq('id', reciboId)
      .maybeSingle();
    if (error) return null;
    return lerRecibo(data);
  } catch {
    return null;
  }
}

/** Recibo vivo da conta neste rascunho (o de maior `seq` que não ficou `sem_efeito`), para a RECUSA não afirmar
 *  "não enviado" sem prova: a recusa do `preparar_envio` (contas_mudaram, ja_enviado_diverge…) não diz se uma
 *  tentativa anterior já criou documento. `{ lido: false }` = não consegui conferir (≠ ausente). */
export async function reciboVivoDaConta(
  supabase: SubmitClient,
  rascunhoId: string,
  account: ContaRecibo,
): Promise<{ lido: true; recibo: ReciboLido | null } | { lido: false }> {
  try {
    const { data, error } = await supabase
      .from('pedido_recibo_conta')
      .select('id, account, estado, erp_id, erp_numero, valor_observado, total_enviado, total_completo, confirmada_em')
      .eq('rascunho_id', rascunhoId)
      .eq('account', account)
      .neq('estado', 'sem_efeito')
      .order('seq', { ascending: false })
      .limit(1);
    if (error || !Array.isArray(data)) return { lido: false };
    if (data.length === 0) return { lido: true, recibo: null };
    const recibo = lerRecibo(data[0]);
    return recibo ? { lido: true, recibo } : { lido: false };
  } catch {
    return { lido: false };
  }
}
