// Detalhe completo de um pedido por (origin, id). A listagem (view order_feed) é
// enxuta de propósito — itens completos, payload de parcelas e endereço só são
// buscados quando o usuário abre o painel, imprime ou compartilha.
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { useAuth } from '@/contexts/AuthContext';
import { omiePayloadDoJson } from '@/lib/pedido/itens-json';
import { condicaoDaLinha, resolverCondicaoDoCupom } from '@/components/sales/print/condicaoDoCupom';
import { lerContatoOperacional, lerPerfilContato } from '@/lib/contato-cliente';
import { decodeHtml, type OrderDetail, type OrderFeedRow } from './types';
import { mapAfiacaoDetail, mapSalesDetail } from './feed';

/** O pedido não existe (ou foi excluído) — não é falha de leitura: não se repete nem se oferece "tentar de novo". */
export class PedidoNaoEncontrado extends Error {
  constructor(id: string) {
    super(`Pedido não encontrado (${id})`);
    this.name = 'PedidoNaoEncontrado';
  }
}

// Key compartilhada entre o painel (useQuery) e as ações imperativas
// (imprimir/compartilhar via queryClient.fetchQuery) — mesmo cache, sem fetch dobrado.
export const orderDetailQueryKey = (
  userId: string | undefined,
  origin: OrderFeedRow['origin'],
  id: string,
) => ['order-detail', userId, origin, id] as const;

/**
 * Key do CONTATO do pedido — separada do detalhe (revisão /sales #39): o detalhe aquece no hover e abre
 * o painel, que não mostra contato; ler o contato ali gravava no ledger uma leitura que ninguém pediu.
 */
export const contatoDoPedidoQueryKey = (
  userId: string | undefined,
  origin: OrderFeedRow['origin'],
  id: string,
) => ['order-contato', userId, origin, id] as const;

// fallbackName: nome vindo da listagem (view) — usado se a consulta de profile
// falhar transitoriamente, pra impressão/share não saírem como "Cliente" genérico.
// O contato NÃO vem aqui: é do cupom (`fetchContatoDoPedido`, lido só no clique de imprimir).
export async function fetchOrderDetail(
  origin: OrderFeedRow['origin'],
  id: string,
  fallbackName: string | null | undefined,
): Promise<OrderDetail> {
  let order;
  let payloadIndisponivel = false;
  if (origin === 'sales') {
    // Colunas explícitas (PR0.0-bis): omie_payload/omie_response fechados à leitura de
    // `authenticated` — um `.select('*')` daria 42501 (o * inteiro cai).
    const { data, error } = await supabase
      .from('sales_orders')
      .select('id, customer_user_id, items, subtotal, discount, total, status, notes, account, omie_pedido_id, omie_numero_pedido, created_at, hash_payload')
      .eq('id', id)
      .maybeSingle();
    if (error) throw error;
    if (!data) throw new PedidoNaoEncontrado(id);
    order = mapSalesDetail({ ...data, customer_address: null, customer_phone: null });
    // A impressão do cupom lê a condição de pagamento (colunas `condicao_*`, leva 10 — ou o payload do pedido do app)
    // pelo canal staff SECDEF. Degrada honestamente se indisponível; não bloqueia o painel de detalhe por causa da
    // impressão. supabase.rpc RETORNA o erro (não lança) → checa explicitamente e SINALIZA (ausente ≠ silêncio).
    const { data: pl, error: plErr } = await supabase.rpc('staff_get_sales_order_impressao', { p_order_ids: [id] });
    const linha = pl?.find((p) => p.id === id);
    if (plErr || !linha) {
      // Id que não voltou (resposta vazia, sem erro) é leitura incompleta, como no /sales/print (leva 10, P2 da revisão
      // da leva 9): a RPC devolve uma linha para TODO pedido existente.
      if (plErr) console.warn('[useSalesOrderDetail] leitura staff do cupom indisponível (impressão sem condição):', plErr);
      payloadIndisponivel = true;
    } else {
      const payload = omiePayloadDoJson(linha.omie_payload ?? null, `sales_orders ${id}`);
      if (payload) order.omie_payload = payload;
      order.condicao_cupom = resolverCondicaoDoCupom({
        origemOmie: order.origem_omie,
        status: order.status,
        condicao: condicaoDaLinha(linha),
        codigoDoPayload: payload?.cabecalho?.codigo_parcela,
      });
    }
  } else {
    const { data, error } = await supabase.from('orders').select('*').eq('id', id).maybeSingle();
    if (error) throw error;
    if (!data) throw new PedidoNaoEncontrado(id);
    order = mapAfiacaoDetail(data);
  }

  const { data: prof, error: profError } = await supabase
    .from('profiles')
    .select('name')
    .eq('user_id', order.customer_user_id)
    .maybeSingle();
  const base = { order, ...(payloadIndisponivel ? { payloadIndisponivel: true } : {}) };
  // Falha transitória do profile não degrada pra "Cliente" se a listagem já
  // sabe o nome (mesma fonte, via view).
  if (profError && !prof) return { ...base, customerName: decodeHtml(fallbackName || 'Cliente') };
  return { ...base, customerName: decodeHtml(prof?.name || fallbackName || 'Cliente') };
}

export interface ContatoDoPedido { endereco: string | null; telefone: string | null; documento: string | null }

/**
 * Contato gravado no pedido + documento do cliente, para o CUPOM. A falha LANÇA (≠ "sem contato") e
 * não fica em cache: quem chama imprime sem esses campos e avisa a equipe (revisão /sales #22). Staff:
 * a RPC operacional (objeto = o pedido/OS, gravada no ledger — por isso só no clique, #39); customer: o
 * próprio pedido pela view-gate e o próprio perfil (onda D).
 */
export async function fetchContatoDoPedido(
  origin: OrderFeedRow['origin'], id: string, customerUserId: string, ehStaff: boolean,
): Promise<ContatoDoPedido> {
  if (ehStaff) {
    const c = (await lerContatoOperacional(origin === 'sales' ? 'pedido' : 'ordem_servico', [id],
      origin === 'sales' ? 'detalhe_pedido' : 'detalhe_os')).get(id);
    return {
      endereco: origin === 'sales' ? c?.pedido_endereco ?? null : null,
      telefone: origin === 'sales' ? c?.pedido_telefone ?? null : null,
      documento: c?.document ?? null,
    };
  }
  // Onda D fatia 4a: o cliente lê o snapshot do PRÓPRIO pedido pela view-gate (as colunas cruas de
  // sales_orders fecham a authenticated em 20261126170000).
  let endereco: string | null = null;
  let telefone: string | null = null;
  if (origin === 'sales') {
    const { data, error } = await supabase
      .from('v_pedido_snapshot_proprio').select('customer_address, customer_phone').eq('id', id).maybeSingle();
    if (error) throw error;
    endereco = data?.customer_address ?? null;
    telefone = data?.customer_phone ?? null;
  }
  return { endereco, telefone, documento: (await lerPerfilContato(customerUserId))?.document ?? null };
}

// Sem placeholderData entre ids: trocar de pedido NUNCA mostra dados do anterior.
export function useSalesOrderDetail(
  row: (Pick<OrderFeedRow, 'origin' | 'id'> & { customer_name?: string | null }) | null,
) {
  const { user } = useAuth();
  return useQuery({
    queryKey: orderDetailQueryKey(user?.id, row?.origin ?? 'sales', row?.id ?? ''),
    enabled: !!row && !!user,
    staleTime: 60_000,
    retry: (falhas, erro) => !(erro instanceof PedidoNaoEncontrado) && falhas < 2,
    queryFn: () => fetchOrderDetail(row!.origin, row!.id, row!.customer_name),
  });
}
