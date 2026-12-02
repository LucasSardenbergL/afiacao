import type { SubmitClient } from './types';
import type { Json } from '@/integrations/supabase/types';

export type SalesOrderAction = 'insert' | 'reuse' | 'skip';

/**
 * Decide o que fazer com a linha de sales_orders de um (checkout_id, account).
 * O sinal de "já no Omie" é omie_pedido_id (NÃO o status — o sync de entrada muda
 * o status p/ faturado/separacao/importado após o envio; usar status reenviaria).
 *  - null                → 'insert'
 *  - omie_pedido_id != null → 'skip'  (idempotência: já está no Omie)
 *  - omie_pedido_id null    → 'reuse' (tentativa anterior não chegou no Omie)
 */
export function decideSalesOrderAction(
  existing: { omie_pedido_id: number | null } | null,
): SalesOrderAction {
  if (!existing) return 'insert';
  if (existing.omie_pedido_id != null) return 'skip';
  return 'reuse';
}

/**
 * O PV vinculado por DUPLICIDADE confere com o carrinho? (ATP 3.3, espelho de
 * `compararCarrinhoPv` em supabase/functions/_shared/atp-pv-omie.ts.) Quando o reenvio é
 * reconciliado, a edge vincula o PV que JÁ existia — com os itens de uma tentativa anterior — e
 * lança avisando. No clique SEGUINTE a linha já tem PID e este módulo PULA a edge: sem esta
 * conferência o carrinho atual seria dado como enviado (Codex 3.3, 2ª rodada).
 * `true` = não foi reconciliado, ou foi e o PV tem os mesmos SKU/quantidade.
 */
export function pvReconciliadoConfere(omieResponse: unknown, itens: unknown): boolean {
  const r = omieResponse as { reconciled?: unknown; consulta?: { pedido_venda_produto?: { det?: unknown }; det?: unknown } } | null;
  if (r?.reconciled !== true) return true;
  const det = r.consulta?.pedido_venda_produto?.det ?? r.consulta?.det;
  if (!Array.isArray(det) || det.length === 0 || !Array.isArray(itens)) return false;
  const soma = (pares: Array<[unknown, unknown]>): Map<number, number> | null => {
    const m = new Map<number, number>();
    for (const [c, q] of pares) {
      if (!/^[0-9]{1,18}$/.test(String(c ?? '')) || Number(c) <= 0) return null;
      if (typeof q !== 'number' || !Number.isFinite(q) || q <= 0) return null;
      m.set(Number(c), (m.get(Number(c)) ?? 0) + q);
    }
    return m;
  };
  const pv = soma(det.map((e) => {
    const p = (e as { produto?: { codigo_produto?: unknown; quantidade?: unknown } })?.produto;
    return [p?.codigo_produto, p?.quantidade];
  }));
  const carrinho = soma(itens.map((i) => {
    const x = i as { omie_codigo_produto?: unknown; quantidade?: unknown };
    return [x?.omie_codigo_produto, x?.quantidade];
  }));
  if (!pv || !carrinho || pv.size !== carrinho.size) return false;
  for (const [sku, q] of carrinho) {
    if (!pv.has(sku) || Math.abs((pv.get(sku) ?? 0) - q) > 1e-6) return false;
  }
  return true;
}

export interface EnsureSalesOrderArgs {
  checkoutId: string;
  account: string;
  origem: string | null;
  atendimentoId: string | null;
  fields: {
    // sales_orders.items é NOT NULL (types.ts regenerado em 2026-12-01 tipa o insert/update como NonNullable<Json>)
    customer_user_id: string; created_by: string; items: NonNullable<Json>;
    subtotal: number; total: number; notes: string | null;
    customer_document: string | null;
    customer_address: string | null; customer_phone: string | null; ready_by_date: string | null;
  };
}

/**
 * Garante 1 linha de sales_orders por (checkout_id, account), idempotente:
 *  - já no Omie (omie_pedido_id) → não toca; alreadySent=true → o caller PULA o edge.
 *  - rascunho                    → atualiza os campos do carrinho atual; reusa o id.
 *  - inexistente                 → insere; em corrida (23505) re-busca e reusa.
 * O id é estável entre retries do mesmo checkout → a chave determinística PV_<id> também.
 */
export async function ensureSalesOrderRow(
  supabase: SubmitClient,
  args: EnsureSalesOrderArgs,
): Promise<{ id: string; alreadySent: boolean; pvDivergente?: boolean }> {
  const { checkoutId, account, origem, atendimentoId, fields } = args;

  type Existente = { id: string; omie_pedido_id: number | null; omie_response?: unknown };
  // Pela RPC, não por `.from('sales_orders').select(... omie_response)`: omie_response é fechada por
  // coluna para authenticated (o select direto dava 403 e derrubava todo checkout pelo app). A RPC
  // devolve 0/1 linha do par (checkout_id, account) e a `consulta` do PV só quando reconciliado —
  // que é tudo o que pvReconciliadoConfere lê. Migration 20261121160000.
  const findExisting = async (): Promise<Existente | null> => {
    const { data, error } = await supabase
      .rpc('pedido_por_checkout', { p_checkout_id: checkoutId, p_account: account });
    if (error) throw error;
    const linhas = (data ?? []) as Array<{
      id: string; omie_pedido_id: number | null; pv_reconciliado: boolean; pv_consulta: unknown;
    }>;
    if (linhas.length > 1) {
      // UNIQUE (checkout_id, account) garante ≤1; mais que isso é dado quebrado — não escolher às cegas.
      throw new Error(`pedido_por_checkout devolveu ${linhas.length} linhas para (checkout_id=${checkoutId}, account=${account})`);
    }
    const l = linhas[0];
    if (!l) return null;
    return {
      id: l.id,
      omie_pedido_id: l.omie_pedido_id,
      omie_response: l.pv_reconciliado ? { reconciled: true, consulta: l.pv_consulta } : null,
    };
  };

  // skip/reuse sobre uma linha já lida — o MESMO caminho na 1ª leitura e na re-busca pós-23505
  // (antes a corrida devolvia alreadySent sem conferir o PV reconciliado e sem atualizar o rascunho
  // com o carrinho atual — Codex, 2026-11-21).
  const tratarExistente = async (linha: Existente): Promise<{ id: string; alreadySent: boolean; pvDivergente?: boolean }> => {
    if (decideSalesOrderAction(linha) === 'skip') {
      return { id: linha.id, alreadySent: true, pvDivergente: !pvReconciliadoConfere(linha.omie_response, fields.items) };
    }
    // `omie_pedido_id IS NULL` NO PRÓPRIO UPDATE (leva 11, Codex): entre a leitura acima e aqui, outra tentativa pode
    // ter enviado o pedido ao Omie — o reuso regravaria itens e total de um recibo já confirmado. 0 linhas = isso
    // aconteceu. NÃO vira "já enviado": o PV é o carrinho da OUTRA tentativa (a assinatura do checkout não distingue,
    // p.ex., duas cores do mesmo SKU) e o cupom sairia com este carrinho. Erro, carrinho preservado (Codex no diff).
    const { data: atualizadas, error } = await supabase.from('sales_orders').update({
      items: fields.items, subtotal: fields.subtotal, total: fields.total, notes: fields.notes,
      customer_document: fields.customer_document,
      customer_address: fields.customer_address, customer_phone: fields.customer_phone,
      ready_by_date: fields.ready_by_date,
    }).eq('id', linha.id).is('omie_pedido_id', null).select('id');
    if (error) throw error;
    if (!atualizadas || atualizadas.length === 0) {
      const relida = await findExisting();
      if (relida && relida.id === linha.id && decideSalesOrderAction(relida) === 'skip') {
        throw new Error(
          'Este pedido acabou de ser enviado ao Omie por outra tentativa — confira o pedido na lista antes de enviar de novo. ' +
            'O carrinho desta tela foi mantido.',
        );
      }
      throw new Error(`rascunho ${linha.id} não foi atualizado e não está enviado — estado indeterminado, tente de novo`);
    }
    return { id: linha.id, alreadySent: false };
  };

  const existing = await findExisting();
  if (existing) return tratarExistente(existing);

  const { data, error } = await supabase.from('sales_orders').insert({
    ...fields, status: 'rascunho', account, checkout_id: checkoutId, origem, atendimento_id: atendimentoId,
  }).select('id').single();

  if (error) {
    if ((error as { code?: string }).code === '23505') {
      const raced = await findExisting();
      if (raced) return tratarExistente(raced);
      // 23505 mas a linha conflitante sumiu antes da re-busca (deleção concorrente rara) —
      // erro contextual em vez do PostgresError 23505 opaco (anti-falha-silenciosa).
      throw new Error(
        `Corrida de inserção (23505) em sales_orders (checkout_id=${checkoutId}, account=${account}): a linha conflitante sumiu antes da re-busca — tente novamente.`,
      );
    }
    throw error;
  }
  return { id: data.id, alreadySent: false };
}
