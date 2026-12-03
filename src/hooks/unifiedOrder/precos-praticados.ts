/**
 * Último preço PRATICADO do cliente, por conta — a leitura que o Novo Pedido (`useCustomerSelection`)
 * e a edição de pedido (`useSalesOrderEdit`) fazem com a MESMA regra. Fonte de verdade: a RPC
 * `get_ultimos_precos_cliente` (lê `order_items`, ordenada por `order_date_kpi`); o mapeamento
 * product_id → (omie_codigo_produto, conta) separa as contas (códigos colidem entre Oben e Colacor —
 * `montarPrecosLocaisPorConta`).
 */
import { supabase } from '@/integrations/supabase/client';
import { logger } from '@/lib/logger';
import { montarPrecosLocaisPorConta, type PrecosLocaisPorConta } from './precos-por-conta';
import type { Product, ProductCartItem } from './types';

export type LinhaPrecoPraticado = { product_id: string; unit_price: number; ultimo_praticado_em?: string | null };

const PRECOS_LOCAIS_VAZIOS: PrecosLocaisPorConta = { oben: {}, colacor: {}, datasOben: {}, datasColacor: {} };

/** Resolve as linhas da RPC em DOIS mapas account-aware (oben/colacor). Falha do mapeamento degrada
 *  para o preço de tabela (mapas vazios), com rastro — nunca R$ 0. */
export async function resolverPrecosLocaisPorConta(
  localPriceRows: LinhaPrecoPraticado[] | null,
  opcoes: { estrito?: boolean } = {},
): Promise<PrecosLocaisPorConta> {
  if (!localPriceRows || localPriceRows.length === 0) return { ...PRECOS_LOCAIS_VAZIOS };
  const localPricesByProduct: Record<string, number> = {};
  const datasByProduct: Record<string, string | null> = {};
  for (const row of localPriceRows) {
    // get_ultimos vem DISTINCT ON (product_id) ORDER BY data DESC → a 1ª linha por
    // produto é a mais recente; capturamos a data DELA junto com o preço.
    if (!localPricesByProduct[row.product_id]) {
      localPricesByProduct[row.product_id] = row.unit_price;
      datasByProduct[row.product_id] = row.ultimo_praticado_em ?? null;
    }
  }
  const productIds = Object.keys(localPricesByProduct);
  if (productIds.length === 0) return { ...PRECOS_LOCAIS_VAZIOS };
  const { data: productMappings, error } = await supabase
    .from('omie_products').select('id, omie_codigo_produto, account').in('id', productIds);
  // Falha do mapeamento → degrada honesto (cada conta cai p/ o preço de tabela
  // `valor_unitario`, nunca R$0), mas deixa RASTRO: sem ele o preço-cliente
  // sumiria silencioso mesmo com a RPC tendo retornado preços (Codex P2).
  // `estrito` (edição de pedido): a falha do mapeamento LANÇA, para o caller avisar o vendedor — com
  // mapas vazios o item nasceria pela tabela calado, embora a RPC tenha devolvido o praticado (Codex).
  if (error && opcoes.estrito) throw error;
  if (error) {
    logger.warn('resolveLocalPricesByOmieCode: mapeamento omie_products falhou (degrada p/ preço de tabela)', {
      stage: 'resolve_local_prices_omie_map',
      productIdsCount: productIds.length,
      error,
    });
  }
  return montarPrecosLocaisPorConta(localPricesByProduct, productMappings ?? [], datasByProduct);
}

/** Lê e resolve os preços praticados de UM cliente. Lança se a RPC OU o mapeamento falhar (o caller
 *  decide a degradação e o aviso). */
export async function carregarPrecosPraticados(customerUserId: string): Promise<PrecosLocaisPorConta> {
  const { data, error } = await supabase.rpc('get_ultimos_precos_cliente', { p_customer: customerUserId });
  if (error) throw error;
  return resolverPrecosLocaisPorConta((data as LinhaPrecoPraticado[] | null) ?? null, { estrito: true });
}

/**
 * #4413 (P0-9) — política do Lucas (2026-12-02): "provisório + trava no fechar". Sem o praticado do
 * cliente, o preço de tabela é PROVISÓRIO: o pedido só fecha com a leitura de volta (`ok`) ou com o
 * vendedor confirmando a tabela. Devolve a mensagem do bloqueio, ou `null`.
 */
export function bloqueioPorPrecoPraticado(
  estado: 'ok' | 'indisponivel', tabelaConfirmada: boolean, temProduto = true,
): string | null {
  // O praticado é preço de PRODUTO: a OS só de serviços não depende dele (Codex r2 do PR 2).
  if (estado === 'ok' || tabelaConfirmada || !temProduto) return null;
  return 'Os últimos preços deste cliente não carregaram';
}

/**
 * #4413 (Codex r2 do PR 2) — a linha que o vendedor NÃO editou (`unit_price === precoNascimento`) só fecha
 * no preço que a regra VIGENTE dá (`getProductPrice`). Pega o que a reprecificação não alcançou: o
 * carrinho congelado por um envio pendente de outro cliente com a mesma impressão digital, o rascunho
 * restaurado com o tier carregando e o "Repetir pedido" que nasceu pela closure velha. Devolve a
 * descrição das linhas desatualizadas (vazio = nada a barrar). Tint e linha editada ficam de fora: o
 * preço delas é decisão explícita, não a regra.
 */
export function linhasComPrecoDesatualizado(
  itens: ReadonlyArray<ProductCartItem>,
  precoVigente: (product: Product) => number,
): string[] {
  return itens
    .filter(i => !i.tint_formula_id && i.precoNascimento != null && i.unit_price === i.precoNascimento
      && precoVigente(i.product) !== i.unit_price)
    .map(i => i.product.descricao);
}
