// 2.2 · PR-B3 — as 3 leituras/escritas do front no recibo por conta. Nenhuma é chamada com o gate desligado.
import type { Json } from '@/integrations/supabase/types';
import { mensagemDoErroEdge } from '@/lib/invoke-function';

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
): Promise<
  | { ok: true; legado: false; rascunhoId: string }
  | { ok: true; legado: true }
  | { ok: false; mensagem: string; pendentes?: string[]; anteriorNoOmie?: true }
> {
  const { data, error } = await supabase.rpc('abrir_ou_retomar_rascunho', {
    p_titular: titularUserId, p_novo: true, p_chave_comando: checkoutId,
  });
  if (error) return { ok: false, mensagem: `Não consegui abrir o pedido no servidor (${error.code ?? 'sem código'}: ${error.message}). Nada foi enviado.` };
  const d = (data ?? null) as { decisao?: unknown; rascunho_id?: unknown } | null;
  if (d?.decisao === 'legado' && (d.rascunho_id === null || d.rascunho_id === undefined)) return { ok: true, legado: true };
  if (d?.decisao === 'indeterminado' && (d as { motivo?: unknown }).motivo === 'checkout_legado_e_rascunho') {
    return { ok: false, mensagem: 'Este pedido já foi enviado por dois caminhos (uma aba antiga e esta). Nada foi enviado agora: confira no Omie o que já existe antes de enviar de novo.' };
  }
  // B8 (P1): um pedido anterior deste cliente tem tentativa que pode ter chegado ao Omie sem conferência. O envelope
  // novo não abre outro pedido (seria o 2º PV); quem chama resolve os recibos pela edge e repete.
  if (d?.decisao === 'indeterminado' && (d as { motivo?: unknown }).motivo === 'pendente_anterior') {
    const lista = (d as { pendentes?: unknown }).pendentes;
    const pendentes = Array.isArray(lista)
      ? lista.map((p) => (p as { recibo_id?: unknown } | null)?.recibo_id).filter((id): id is string => typeof id === 'string' && id !== '')
      : [];
    return {
      ok: false,
      pendentes,
      mensagem: 'Um pedido anterior deste cliente pode ter chegado ao Omie e não foi conferido. Nada foi enviado agora: confira no Omie antes de enviar de novo.',
    };
  }
  // B9 (achados 1 e 2): um pedido anterior deste cliente já está no Omie e o vendedor ainda não disse que este é OUTRO
  // pedido — o pedido pela metade, ou a tentativa que foi pendente e se resolveu no Omie. O servidor grava o aviso com
  // ESTE envelope; a ciência é explícita (`cienteDoAnterior`), mandada só por quem MOSTROU o aviso.
  if (d?.decisao === 'indeterminado' && (d as { motivo?: unknown }).motivo === 'anterior_no_omie') {
    return { ok: false, mensagem: mensagemDoAnteriorNoOmie(d), anteriorNoOmie: true };
  }
  if (!d || d.decisao !== 'criado' || typeof d.rascunho_id !== 'string' || d.rascunho_id === '') {
    return { ok: false, mensagem: `O servidor não devolveu o pedido deste checkout (decisão ${String(d?.decisao ?? 'ausente')}). Nada foi enviado.` };
  }
  return { ok: true, legado: false, rascunhoId: d.rascunho_id };
}

/** B9: a ciência explícita do aviso `anterior_no_omie` dado a ESTE envelope (o vendedor leu e mandou de novo). */
export async function cienteDoAnterior(
  supabase: SubmitClient,
  titularUserId: string,
  checkoutId: string,
): Promise<{ ok: true } | { ok: false; mensagem: string }> {
  const { error } = await supabase.rpc('ciente_do_anterior', { p_titular: titularUserId, p_chave_comando: checkoutId });
  if (error) return { ok: false, mensagem: `Não consegui registrar que você conferiu o pedido anterior (${error.code ?? 'sem código'}: ${error.message}). Nada foi enviado.` };
  return { ok: true };
}

/** B10: grava no servidor que ESTA tela mostrou ao vendedor a conta que está no Omie (`recibo_visto`, só o vendedor
 *  dono, idempotente). Sem o visto, o pedido encerrado há menos de 24h para o envelope novo deste cliente uma vez
 *  (`anterior_no_omie`). Falha aqui não muda o envio: o custo é esse clique a mais (fail-closed), nunca um 2º PV. */
export async function marcarReciboVisto(supabase: SubmitClient, reciboId: string): Promise<boolean> {
  try {
    const { data, error } = await supabase.rpc('recibo_visto', { p_recibo_id: reciboId });
    return !error && data === true;
  } catch {
    return false;
  }
}

/** B11: a tela vai mostrar esta tentativa SEM desfecho final ("pendente ERP", "conferir no Omie", a recusa com a
 *  tentativa anterior no Omie). O servidor grava `pendente_em` (a marca do B9, sem janela): o próximo envelope deste
 *  cliente para uma vez até a ciência, mesmo que a edge confirme depois e o vendedor volte dias depois. Nunca lança;
 *  `false` = não gravou (o fallback é a janela do não visto). */
export async function marcarReciboPendenteMostrado(supabase: SubmitClient, reciboId: string): Promise<boolean> {
  try {
    const { data, error } = await supabase.rpc('recibo_pendente_mostrado', { p_recibo_id: reciboId });
    return !error && data === true;
  } catch {
    return false;
  }
}

const NOME_CONTA_RECIBO: Record<string, string> = { oben: 'Oben', colacor: 'Colacor', afiacao: 'Afiação' };

/** O aviso do `anterior_no_omie`: o que já está no Omie (conta e PV) e, no pedido pela metade, o que não foi. */
function mensagemDoAnteriorNoOmie(d: unknown): string {
  const lista = (campo: string): Array<Record<string, unknown>> => {
    const v = (d as Record<string, unknown> | null)?.[campo];
    return Array.isArray(v) ? v.filter((x): x is Record<string, unknown> => !!x && typeof x === 'object') : [];
  };
  const nome = (conta: unknown): string => NOME_CONTA_RECIBO[String(conta)] ?? String(conta);
  const noOmie = lista('anteriores').map((a) => {
    const pv = typeof a.erp_numero === 'string' && a.erp_numero !== '' ? ` (PV ${a.erp_numero})` : '';
    return `${nome(a.account)}${pv}${a.estado === 'divergente' ? ' com itens diferentes' : ''}`;
  });
  const faltando = [...new Set(lista('faltando').map((f) => nome(f.account)))];
  const partes = [
    `O pedido anterior deste cliente já estava no Omie: ${noOmie.length > 0 ? noOmie.join(', ') : 'confira qual'}.`,
    ...(faltando.length > 0 ? [`Ele ficou pela metade: ${faltando.join(', ')} não foi.`] : []),
    'Nada foi enviado agora. Confira no Omie; se este é OUTRO pedido, envie de novo.',
  ];
  return partes.join(' ');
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

/** Resultados da edge que TIRAM a tentativa do caminho: sem efeito provado, terminal (o preparo responde pelo estado)
 *  ou já fora de aberta/despachada. Qualquer outro, ou a mensagem preenchida, é "não destravou". */
const RESOLUCOES_QUE_DESTRAVAM = new Set(['sem_efeito', 'reconciliada', 'cancelado_no_erp', 'nao_aplica']);

/** B5 (P1-1): pede à edge (`omie-vendas-sync`, action `resolver_recibo`, service_role) para resolver a tentativa
 *  ANTERIOR que prende o preparo. A edge nunca envia nada ao Omie: prova o sem efeito (0 despachos, ou ausência
 *  afirmada pela chave) ou reconcilia o documento que existe. `destravou: false` traz a mensagem para o vendedor. */
export async function resolverTentativaAnterior(
  supabase: SubmitClient,
  reciboId: string,
): Promise<{ destravou: true } | { destravou: false; mensagem: string }> {
  try {
    const { data, error } = await supabase.functions.invoke('omie-vendas-sync', {
      body: { action: 'resolver_recibo', recibo_id: reciboId },
    });
    if (error) {
      const m = (await mensagemDoErroEdge(error)) || error.message || 'erro sem mensagem';
      return { destravou: false, mensagem: `Não consegui conferir no Omie a tentativa anterior (${m}). Tente de novo em instantes.` };
    }
    const d = (data ?? null) as { success?: unknown; resultado?: unknown; estado?: unknown; mensagem?: unknown } | null;
    if (d?.success !== true || typeof d.resultado !== 'string') {
      return { destravou: false, mensagem: 'A conferência da tentativa anterior no Omie respondeu de forma ilegível. Tente de novo em instantes.' };
    }
    if (typeof d.mensagem === 'string' && d.mensagem.trim() !== '') return { destravou: false, mensagem: d.mensagem };
    if (!RESOLUCOES_QUE_DESTRAVAM.has(d.resultado) || (d.resultado === 'reconciliada' && d.estado === 'despachada')) {
      return { destravou: false, mensagem: `A tentativa anterior não saiu do caminho (${d.resultado}). Confira no Omie antes de enviar de novo.` };
    }
    return { destravou: true };
  } catch (e: unknown) {
    return { destravou: false, mensagem: `Não consegui conferir no Omie a tentativa anterior (${e instanceof Error ? e.message : 'erro'}). Tente de novo em instantes.` };
  }
}
