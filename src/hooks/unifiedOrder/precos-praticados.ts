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
  // `null` NÃO é "sem histórico" (Codex r6 do PR 2): o PostgREST devolve `data: null, error: null` num 404 de
  // corpo vazio; o cliente sem histórico vem `[]`. No modo estrito, resposta nula é leitura que falhou.
  if (localPriceRows === null && opcoes.estrito) throw new Error('praticado sem resposta');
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
  // Mapeamento VAZIO sem erro para preços que a RPC devolveu também é falha de leitura (Codex r5 do PR 2): o
  // cliente sem histórico já saiu acima (RPC vazia). Parcial é legítimo: o produto fora de `omie_products`
  // também não está no catálogo da tela.
  if (opcoes.estrito && (productMappings?.length ?? 0) === 0) throw new Error('mapeamento do praticado vazio');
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

/** Por que o pedido (ou o orçamento) não pode gravar preço agora. `motivo` vai ao sensor do funil. */
export interface BloqueioDePreco {
  motivo: 'preco_praticado_indisponivel' | 'preco_carregando' | 'preco_desatualizado';
  titulo: string;
  descricao?: string;
}

/**
 * #4413 — a trava de preço de tudo que GRAVA preço novo (envio novo de pedido e orçamento):
 * - P0-9, política do Lucas (2026-12-02), "provisório + trava no fechar": sem o praticado do cliente, a
 *   tabela é PROVISÓRIA — só fecha com a leitura de volta (`ok`) ou com o vendedor confirmando o padrão;
 * - com o tier/config carregando o preço de partida ainda não é firme (Codex r2 do PR 2);
 * - a linha que o vendedor NÃO editou (`unit_price === precoNascimento`, sem tint) só fecha no preço da
 *   regra VIGENTE, calculado sobre o produto do CATÁLOGO carregado — nunca sobre o objeto `product` que
 *   veio no rascunho, que traz a tabela antiga (Codex r3 do PR 2). Fora do catálogo carregado = não dá
 *   para conferir = barra. Pega também o carrinho congelado por envelope de outro cliente e o "Repetir
 *   pedido" pela closure velha (Codex r2).
 * O praticado e o tier são preço de PRODUTO: sem produto (OS só de serviços), nada barra (Codex r2/r3).
 */
export function bloqueioDePrecoNoFechamento(e: {
  praticados: 'ok' | 'indisponivel' | 'carregando';
  tabelaConfirmada: boolean;
  precoCarregando: boolean;
  itens: ReadonlyArray<ProductCartItem>;
  catalogo: ReadonlyArray<Product>;
  precoVigente: (product: Product) => number;
}): BloqueioDePreco | null {
  if (e.itens.length === 0) return null;
  // A leitura do praticado ainda não voltou: os mapas estão vazios e o preço é a tabela (Codex r4 do PR 2).
  if (e.praticados === 'carregando') {
    return { motivo: 'preco_carregando', titulo: 'Aguarde — os últimos preços do cliente ainda estão carregando.' };
  }
  if (e.praticados !== 'ok' && !e.tabelaConfirmada) {
    return {
      motivo: 'preco_praticado_indisponivel',
      titulo: 'Os últimos preços deste cliente não carregaram',
      descricao: 'Tente de novo ou confirme "usar preço padrão" no aviso acima do pedido.',
    };
  }
  if (e.precoCarregando) return { motivo: 'preco_carregando', titulo: 'Aguarde — o preço do cliente ainda está carregando.' };
  const porId = new Map(e.catalogo.map(p => [p.id, p]));
  const desatualizadas = e.itens
    .filter(i => {
      if (i.tint_formula_id) return false;
      // Sem preço de nascimento só a linha de rascunho ANTIGO (antes de a IA nascer pela mesma função): não dá
      // para saber se o vendedor editou nem se a tabela mudou — barra (Codex r4 do PR 2).
      if (i.precoNascimento == null) return true;
      if (i.unit_price !== i.precoNascimento) return false;
      const atual = porId.get(i.product.id);
      return !atual || e.precoVigente(atual) !== i.unit_price;
    })
    .map(i => i.product.descricao);
  if (desatualizadas.length === 0) return null;
  return {
    motivo: 'preco_desatualizado',
    titulo: 'O preço de um item mudou e o carrinho não foi atualizado',
    descricao: `${desatualizadas.join(', ')}. Remova e adicione o item de novo.`,
  };
}
