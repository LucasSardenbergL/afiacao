import { describe, it, expect, vi, beforeEach } from 'vitest';

// Suíte do caminho LEGADO (gate do front desligado): segue valendo depois do B4b — é o caminho do rollback, do
// autoatendimento e do bundle antigo. O caminho LIGADO tem a suíte própria (recibo/__tests__/envio-por-recibo).
vi.mock('@/lib/pedido/recibo-por-conta-gate', () => ({ reciboPorContaNoFront: () => false }));
import type { User } from '@supabase/supabase-js';

// ─── Mocks de módulo (isolam submitOrder da rede/print) ───
vi.mock('@/services/omieService', () => ({
  syncOrderToOmie: vi.fn().mockResolvedValue({ success: true, omie_os: { cNumOS: 'OS1' } }),
}));
vi.mock('../buildPrintData', () => ({ buildPrintData: vi.fn().mockReturnValue([]) }));
// Mantém o `missingAccountIdentities` REAL (o preflight do submit roda com lógica
// de verdade); só as funções de I/O/format são stubadas.
vi.mock('../helpers', async (importOriginal) => {
  const actual = await importOriginal<typeof import('../helpers')>();
  return {
    ...actual,
    formatCustomerAddress: vi.fn().mockReturnValue('Rua X, 1'),
    resolveCustomerPhone: vi.fn().mockResolvedValue('11999999999'),
    getToolName: vi.fn().mockReturnValue('Tool'),
    findParcelaDesc: vi.fn().mockReturnValue(''),
  };
});
vi.mock('@/lib/logger', () => ({
  logger: { info: vi.fn(), error: vi.fn(), critical: vi.fn(), warn: vi.fn() },
}));

import { submitOrder } from '../submitOrder';
import { buildPrintData } from '../buildPrintData';
import { syncOrderToOmie } from '@/services/omieService';
import type { SubmitOrderParams, SubmitClient } from '../types';
import type { OmieCustomer, ProductCartItem, ServiceCartItem } from '@/hooks/unifiedOrder/types';

// ─── Mock supabase (injetado via params) ───
interface MakeSupabaseOpts {
  insertError?: unknown;
  insertId?: string;
  invokeImpl?: (body: { action?: string }) => { data?: unknown; error?: unknown };
  /** Ids de omie_products que o preflight de vendabilidade deve ver como inativos. */
  produtosInativos?: string[];
  /** Força erro na query do preflight de vendabilidade (fail-closed). */
  preflightError?: unknown;
  /** Linha existente devolvida pelo lookup idempotente de sales_orders
   *  (default null → todo teste vai pro INSERT). */
  lookupExisting?: { id: string; omie_pedido_id: number | null };
}
function makeSupabase(opts: MakeSupabaseOpts = {}) {
  // ── caminho do INSERT: .from('sales_orders').insert().select('id').single() ──
  const single = vi.fn().mockResolvedValue({
    data: opts.insertError ? null : { id: opts.insertId ?? 'so-1' },
    error: opts.insertError ?? null,
  });
  const insertSelect = vi.fn().mockReturnValue({ single });
  const insert = vi.fn().mockReturnValue({ select: insertSelect });
  // ── caminho do PREFLIGHT de vendabilidade: .from('omie_products')
  //    .select('id, ativo').in('id', ids). Default: todos os ids do carrinho ATIVOS
  //    (preflight passa) — só `produtosInativos` marca inativo. ──
  const inativosSet = new Set(opts.produtosInativos ?? []);
  const from = vi.fn().mockImplementation((table: string) => {
    if (table === 'omie_products') {
      return {
        select: () => ({
          in: (_col: string, ids: string[]) =>
            Promise.resolve({
              data: opts.preflightError ? null : ids.map((id) => ({ id, ativo: !inativosSet.has(id) })),
              error: opts.preflightError ?? null,
            }),
        }),
      };
    }
    return { insert };
  });
  const invoke = vi.fn().mockImplementation(async (_name: string, arg: { body: { action?: string } }) =>
    opts.invokeImpl ? opts.invokeImpl(arg.body) : { data: { omie_numero_pedido: '999' }, error: null },
  );
  // Lookup idempotente pela RPC pedido_por_checkout (omie_response é fechada por coluna; o select
  // direto dava 403). Fase 0 (sem linha prévia) → [] → ensureSalesOrderRow vai pro INSERT.
  const rpc = vi.fn().mockImplementation(async (nome: string) => {
    if (nome !== 'pedido_por_checkout') throw new Error(`rpc inesperada no teste: ${nome}`);
    const e = opts.lookupExisting;
    return { data: e ? [{ id: e.id, omie_pedido_id: e.omie_pedido_id, pv_reconciliado: false, pv_consulta: null }] : [], error: null };
  });
  const client = { from, rpc, functions: { invoke } } as unknown as SubmitClient;
  return { client, from, insert, invoke };
}

const customer = {
  codigo_cliente: 100,
  codigo_cliente_colacor: 200,
  codigo_vendedor: 5,
  codigo_vendedor_colacor: 6,
  razao_social: 'ACME LTDA',
  nome_fantasia: 'ACME',
  cnpj_cpf: '12345678000199',
} as OmieCustomer;

const user = { id: 'user-1' } as User;

function obenItem(): ProductCartItem {
  return {
    type: 'product', account: 'oben', quantity: 2, unit_price: 10,
    // omie_codigo_produto NUMÉRICO como no tipo real (a reserva ATP valida Number.isFinite)
    product: { id: 'p1', omie_codigo_produto: 111, codigo: 'C1', descricao: 'Lixa', unidade: 'UN' },
  } as unknown as ProductCartItem;
}
function colacorAcabado(): ProductCartItem {
  return {
    type: 'product', account: 'colacor', quantity: 1, unit_price: 50,
    product: { id: 'p2', omie_codigo_produto: 'COL1', codigo: 'C2', descricao: 'Disco acabado', unidade: 'UN', metadata: { tipo_produto: '04' } },
  } as unknown as ProductCartItem;
}
// Produto acabado sinalizado pela COLUNA dedicada (não metadata) — caminho novo pós-Migration 2026-06-04.
function colacorAcabadoColuna(): ProductCartItem {
  return {
    type: 'product', account: 'colacor', quantity: 1, unit_price: 50,
    product: { id: 'p3', omie_codigo_produto: 'COL2', codigo: 'C3', descricao: 'Disco acabado coluna', unidade: 'UN', tipo_produto: '04' },
  } as unknown as ProductCartItem;
}
function serviceItem(): ServiceCartItem {
  return {
    type: 'service', quantity: 1, notes: '', photos: [],
    servico: { descricao: 'Afiação padrão', omie_codigo_servico: 'SVC1' },
    userTool: { id: 't1', tool_category_id: 'tc1', specifications: {} },
  } as unknown as ServiceCartItem;
}
// Cliente sintético do autoatendimento (isCustomerMode): codigo_cliente=0, SEM código por-conta.
const customerSintetico = {
  codigo_cliente: 0,
  codigo_vendedor: null,
  razao_social: 'Cliente Final',
  nome_fantasia: '',
  cnpj_cpf: '11122233344',
} as OmieCustomer;

function makeParams(over: Partial<SubmitOrderParams> & { supabase: SubmitClient }): SubmitOrderParams {
  return {
    customer, customerUserId: 'cu-1', user,
    cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [] },
    subtotals: { oben: 0, colacor: 0, service: 0 },
    volumes: { oben: 0, colacor: 0 },
    payment: { parcelaOben: '1', parcelaColacor: '1', afiacaoMethod: 'pix', formasPagamentoOben: [], formasPagamentoColacor: [] },
    delivery: { option: 'balcao', selectedAddress: undefined },
    meta: { notes: '', readyByDate: '', ordemCompra: '' },
    companyProfiles: {},
    defaultProductionAssigneeId: null,
    getServicePrice: () => 0,
    checkoutId: 'test-checkout',
    origem: null,
    atendimentoId: null,
    ...over,
  } as SubmitOrderParams;
}

beforeEach(() => vi.clearAllMocks());

describe('submitOrder', () => {
  it('carrinho vazio → erro de validação, sem insert', async () => {
    const { client, insert } = makeSupabase();
    const r = await submitOrder(makeParams({ supabase: client }));
    expect(r.success).toBe(false);
    expect(r.errors[0]).toEqual({ step: 'validate', message: 'Carrinho vazio' });
    expect(insert).not.toHaveBeenCalled();
  });

  // PR 8.2: o cliente do pedido nunca é o vendedor (antes: `customer_user_id = customerUserId || user.id`).
  it('8.2: staff SEM cadastro do cliente → validate_cliente, sem insert e sem Omie', async () => {
    const { client, insert, invoke } = makeSupabase({ insertId: 'so-oben' });
    const r = await submitOrder(makeParams({
      supabase: client, customerUserId: null,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(false);
    expect(r.errors[0].step).toBe('validate_cliente');
    expect(r.errors[0].message).toContain('identificar o cliente no app');
    expect(insert).not.toHaveBeenCalled();
    expect(invoke).not.toHaveBeenCalled();
  });

  it('8.2: staff COM cadastro grava o CLIENTE em customer_user_id, nunca o vendedor', async () => {
    const { client, insert } = makeSupabase({ insertId: 'so-oben' });
    await submitOrder(makeParams({
      supabase: client, customerUserId: 'cu-1',
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(insert).toHaveBeenCalledWith(expect.objectContaining({ customer_user_id: 'cu-1' }));
    expect(insert).not.toHaveBeenCalledWith(expect.objectContaining({ customer_user_id: user.id }));
  });

  it('8.2: autoatendimento sem customerUserId NÃO é barrado (o cliente é o próprio usuário)', async () => {
    const { client } = makeSupabase({ insertId: 'so-x' });
    const r = await submitOrder(makeParams({
      supabase: client, customerUserId: null, isCustomerMode: true,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
    }));
    expect(r.errors.some((e) => e.step === 'validate_cliente')).toBe(false);
  });

  it('Oben+Colacor com itens mas SEM código Colacor → fail-closed: bloqueia TUDO antes de qualquer insert', async () => {
    const { client, insert, invoke } = makeSupabase();
    const custSemColacor = { ...customer, codigo_cliente_colacor: null } as OmieCustomer;
    const r = await submitOrder(makeParams({
      supabase: client,
      customer: custSemColacor,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [colacorAcabado()], serviceItems: [] },
      subtotals: { oben: 20, colacor: 50, service: 0 },
    }));
    expect(r.success).toBe(false);
    expect(r.errors[0].step).toBe('validate_identity');
    expect(r.errors[0].message).toContain('Colacor');
    // Invariante: não insere NADA (nem o Oben válido) nem chama o Omie — não enviar pela metade.
    expect(insert).not.toHaveBeenCalled();
    expect(invoke).not.toHaveBeenCalled();
  });

  it('produto INATIVO no carrinho → bloqueia (validate_vendabilidade) antes de qualquer insert/Omie', async () => {
    const { client, insert, invoke } = makeSupabase({ produtosInativos: ['p1'] });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] }, // obenItem → id 'p1'
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(false);
    expect(r.errors[0].step).toBe('validate_vendabilidade');
    expect(r.errors[0].message).toContain('C1'); // código do obenItem aparece na mensagem
    // Invariante money-path: não registra NADA local nem cria PV no ERP.
    expect(insert).not.toHaveBeenCalled();
    expect(invoke).not.toHaveBeenCalled();
  });

  it('Oben: insert ok + Omie ok → success + PV no results', async () => {
    const { client, insert, invoke } = makeSupabase({ insertId: 'so-oben' });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(true);
    expect(insert).toHaveBeenCalledWith(expect.objectContaining({ account: 'oben', status: 'rascunho' }));
    expect(invoke).toHaveBeenCalledWith('omie-vendas-sync', expect.objectContaining({
      body: expect.objectContaining({ action: 'criar_pedido', account: 'oben' }),
    }));
    expect(r.results.some((s) => s.includes('PV Oben'))).toBe(true);
    // Sync Omie OK → confirmação total → o caller pode limpar o carrinho + resetar o checkout_id.
    expect(r.allConfirmed).toBe(true);
  });

  it('Oben: insert FALHA → aborta e NÃO chama o Omie', async () => {
    const { client, invoke } = makeSupabase({ insertError: { message: 'rls denied' } });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(false);
    expect(r.errors.some((e) => e.step === 'insert_oben')).toBe(true);
    expect(invoke).not.toHaveBeenCalled(); // invariante: sem registro local, não cria PV no ERP
  });

  it('Oben: insert ok + Omie FALHA → não aborta, marca pendente ERP', async () => {
    const { client } = makeSupabase({
      insertId: 'so-oben',
      invokeImpl: () => ({ data: null, error: { message: 'omie timeout' } }),
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(true);
    expect(r.results.some((s) => s.includes('pendente ERP'))).toBe(true);
    expect(r.errors.some((e) => e.step === 'sync_oben_omie')).toBe(true);
    // Pendente ERP → NÃO é confirmação total → o caller mantém o carrinho/checkout_id p/ retry idempotente.
    expect(r.allConfirmed).toBe(false);
    // L2-b: o cupom recebe a confirmação POR CONTA — a Oben pendente não imprime via.
    expect(vi.mocked(buildPrintData).mock.calls.at(-1)?.[0].contasConfirmadas)
      .toEqual({ oben: false, colacor: true, afiacao: true });
  });

  it('Colacor produto acabado + responsável setado → cria ordem de produção', async () => {
    const { client, invoke } = makeSupabase({
      insertId: 'so-col',
      invokeImpl: (body) => body.action === 'criar_pedido'
        ? { data: { omie_numero_pedido: '777' }, error: null }
        : { data: { ok: true }, error: null },
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [], colacorProductItems: [colacorAcabado()], serviceItems: [] },
      subtotals: { oben: 0, colacor: 50, service: 0 },
      defaultProductionAssigneeId: 'assignee-1',
    }));
    expect(r.success).toBe(true);
    expect(invoke).toHaveBeenCalledWith('omie-vendas-sync', expect.objectContaining({
      body: expect.objectContaining({ action: 'criar_ordem_producao', account: 'colacor' }),
    }));
  });

  it('Colacor produto acabado pela COLUNA tipo_produto → cria ordem de produção (caminho novo)', async () => {
    const { client, invoke } = makeSupabase({
      insertId: 'so-col2',
      invokeImpl: (body) => body.action === 'criar_pedido'
        ? { data: { omie_numero_pedido: '779' }, error: null }
        : { data: { ok: true }, error: null },
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [], colacorProductItems: [colacorAcabadoColuna()], serviceItems: [] },
      subtotals: { oben: 0, colacor: 50, service: 0 },
      defaultProductionAssigneeId: 'assignee-1',
    }));
    expect(r.success).toBe(true);
    expect(invoke).toHaveBeenCalledWith('omie-vendas-sync', expect.objectContaining({
      body: expect.objectContaining({ action: 'criar_ordem_producao', account: 'colacor' }),
    }));
  });

  it('Colacor produto acabado SEM responsável → não cria OP, erro registrado, success ainda true', async () => {
    const { client, invoke } = makeSupabase({
      insertId: 'so-col',
      invokeImpl: (body) => ({ data: { omie_numero_pedido: '888' }, error: body.action === 'criar_ordem_producao' ? { message: 'x' } : null }),
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [], colacorProductItems: [colacorAcabado()], serviceItems: [] },
      subtotals: { oben: 0, colacor: 50, service: 0 },
      defaultProductionAssigneeId: null,
    }));
    expect(r.success).toBe(true);
    expect(r.errors.some((e) => e.step === 'create_production_order')).toBe(true);
    // nunca chamou criar_ordem_producao (sem responsável)
    const opCalls = invoke.mock.calls.filter((c) => (c[1] as { body: { action?: string } }).body.action === 'criar_ordem_producao');
    expect(opCalls).toHaveLength(0);
  });

  it('8.4: OP recusada pelo Omie (desfecho falhou) vira erro do envio com o produto e o motivo', async () => {
    const { client } = makeSupabase({
      insertId: 'so-op1',
      invokeImpl: (body) => body.action === 'criar_ordem_producao'
        ? { data: { success: false, falhas: 1, desfecho: [{ status: 'falhou', descricao: 'BASE X', motivo: 'sem estrutura' }] }, error: null }
        : { data: { omie_numero_pedido: '901' }, error: null },
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [], colacorProductItems: [colacorAcabado()], serviceItems: [] },
      subtotals: { oben: 0, colacor: 50, service: 0 },
      defaultProductionAssigneeId: 'assignee-1',
    }));
    const op = r.errors.filter((e) => e.step === 'create_production_order');
    expect(op).toHaveLength(1);
    expect(op[0].message).toContain('BASE X');
    expect(op[0].message).toContain('Não crie à mão'); expect(op[0].message).not.toContain('sem estrutura'); // texto cru do Omie fica no log
  });

  it('8.4: erro do invoke da OP (antes ignorado) também vira erro do envio', async () => {
    const { client } = makeSupabase({
      insertId: 'so-op2',
      invokeImpl: (body) => body.action === 'criar_ordem_producao'
        ? { data: null, error: { message: 'edge caiu' } }
        : { data: { omie_numero_pedido: '902' }, error: null },
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [], colacorProductItems: [colacorAcabado()], serviceItems: [] },
      subtotals: { oben: 0, colacor: 50, service: 0 },
      defaultProductionAssigneeId: 'assignee-1',
    }));
    expect(r.errors.some((e) => e.step === 'create_production_order' && e.message.includes('Não crie à mão') && !e.message.includes('edge caiu'))).toBe(true);
    // Transporte = resultado indeterminado (a edge pode ter criado ou ainda estar criando): nunca manda criar à mão.
    expect(r.errors.some((e) => e.step === 'create_production_order' && e.message.includes('Não crie à mão'))).toBe(true);
  });

  it('8.4: invoke da OP que LANÇA (rede caiu no meio) também manda conferir por produto', async () => {
    const { client } = makeSupabase({
      insertId: 'so-op3',
      invokeImpl: (body) => {
        if (body.action === 'criar_ordem_producao') throw new Error('Failed to fetch');
        return { data: { omie_numero_pedido: '903' }, error: null };
      },
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [], colacorProductItems: [colacorAcabado()], serviceItems: [] },
      subtotals: { oben: 0, colacor: 50, service: 0 },
      defaultProductionAssigneeId: 'assignee-1',
    }));
    const op = r.errors.filter((e) => e.step === 'create_production_order');
    expect(op).toHaveLength(1);
    expect(op[0].message).not.toContain('Failed to fetch');
    expect(op[0].message).toContain('Não crie à mão');
  });

  it('Modo cliente (autoatendimento): OS de afiação NÃO é bloqueada pelo preflight (cliente sintético code 0)', async () => {
    const { client } = makeSupabase();
    const r = await submitOrder(makeParams({
      supabase: client,
      customer: customerSintetico,           // codigo_cliente=0, sem código afiação
      isCustomerMode: true,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      subtotals: { oben: 0, colacor: 0, service: 30 },
    }));
    // Não pode ser bloqueado por identidade — o edge resolve por user/documento.
    expect(r.errors.some((e) => e.step === 'validate_identity')).toBe(false);
    // Mantém o comportamento antigo: customerOmieCode cai no codigo_cliente (0), não vira undefined.
    expect(syncOrderToOmie).toHaveBeenCalled();
    const staffCtx = vi.mocked(syncOrderToOmie).mock.calls[0][4];
    expect(staffCtx).toMatchObject({ customerOmieCode: 0 });
  });

  it('Staff: OS de afiação SEM código afiação → fail-closed (não chama o Omie)', async () => {
    const { client } = makeSupabase();
    // `customer` (staff) tem oben+colacor mas NÃO tem codigo_cliente_afiacao.
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      subtotals: { oben: 0, colacor: 0, service: 30 },
    }));
    expect(r.success).toBe(false);
    expect(r.errors[0].step).toBe('validate_identity');
    expect(r.errors[0].message).toContain('Afiação');
    expect(syncOrderToOmie).not.toHaveBeenCalled();
  });

  it('Colacor: PV usa o cliente E o vendedor POR-CONTA (200/6), nunca o Oben (100/5)', async () => {
    const { client, invoke } = makeSupabase({ insertId: 'so-col' });
    await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [], colacorProductItems: [colacorAcabado()], serviceItems: [] },
      subtotals: { oben: 0, colacor: 50, service: 0 },
      defaultProductionAssigneeId: 'assignee-1',
    }));
    const colacorPedido = invoke.mock.calls.find((c) => {
      const b = (c[1] as { body: { action?: string; account?: string } }).body;
      return b.action === 'criar_pedido' && b.account === 'colacor';
    });
    expect(colacorPedido).toBeDefined();
    const body = (colacorPedido![1] as { body: { codigo_cliente?: number; codigo_vendedor?: number } }).body;
    expect(body.codigo_cliente).toBe(200);   // colacor, não 100 (oben)
    expect(body.codigo_vendedor).toBe(6);    // colacor, não 5 (oben)
  });

  it('trava de crédito Oben: edge devolve blocked → degrada honesto (results/errors/allConfirmed/bloqueiosCredito)', async () => {
    const { client } = makeSupabase({
      insertId: 'so-oben',
      invokeImpl: () => ({
        data: { success: false, blocked: 'credito', gate: { vencido: 1234.56, titulos: 3, motivo: 'vencido_60d_sem_excecao' } },
        error: null,
      }),
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(true);
    // NUNCA "parecer enviado": o resultado nomeia o bloqueio e o erro carrega a instrução.
    expect(r.results).toContain('PV Oben (bloqueado: crédito)');
    expect(r.results.some((s) => /PV Oben \d/.test(s))).toBe(false);
    expect(r.errors.some((e) => e.step === 'bloqueio_credito_oben')).toBe(true);
    // Bloqueio ≠ confirmação → carrinho/checkout preservados p/ reenviar após a exceção.
    expect(r.allConfirmed).toBe(false);
    // Contexto estruturado p/ a UI de exceção (por PEDIDO).
    expect(r.bloqueiosCredito).toEqual([
      expect.objectContaining({
        account: 'oben', salesOrderId: 'so-oben', omieCodigoCliente: 100,
        nomeCliente: 'ACME', vencido: 1234.56, titulos: 3,
      }),
    ]);
  });

  it('trava de crédito do GRUPO: dívida em OUTRA empresa aparece nomeada na mensagem e nos pares', async () => {
    const { client } = makeSupabase({
      insertId: 'so-oben',
      invokeImpl: () => ({
        data: {
          success: false, blocked: 'credito',
          gate: {
            vencido: 650, titulos: 2, motivo: 'vencido_60d_sem_excecao',
            pares: [
              { company: 'colacor_sc', codigo: 202, vencido: 500, titulos: 1, vencimento_mais_antigo: '2026-08-01' },
              { company: 'oben', codigo: 100, vencido: 150, titulos: 1, vencimento_mais_antigo: '2026-09-01' },
            ],
          },
        },
        error: null,
      }),
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    const msg = r.errors.find((e) => e.step === 'bloqueio_credito_oben')?.message ?? '';
    expect(msg).toContain('Colacor SC R$ 500,00');
    expect(msg).toContain('Oben R$ 150,00');
    expect(r.bloqueiosCredito?.[0]).toEqual(expect.objectContaining({
      vencido: 650,
      pares: [
        expect.objectContaining({ company: 'colacor_sc', vencido: 500 }),
        expect.objectContaining({ company: 'oben', vencido: 150 }),
      ],
    }));
  });

  it('trava de crédito: par de valor INDETERMINADO (PAGTO PARCIAL) aparece "a confirmar" — não some nem vira R$ 0', async () => {
    const { client } = makeSupabase({
      insertId: 'so-oben',
      invokeImpl: () => ({
        data: {
          success: false, blocked: 'credito',
          gate: {
            vencido: null, titulos: 2, motivo: 'vencido_60d_sem_excecao', valor_indeterminado: true,
            pares: [
              { company: 'colacor_sc', codigo: 202, vencido: null, titulos: 1, vencimento_mais_antigo: '2026-08-01' },
              { company: 'oben', codigo: 100, vencido: 150, titulos: 1, vencimento_mais_antigo: '2026-09-01' },
            ],
          },
        },
        error: null,
      }),
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    const msg = r.errors.find((e) => e.step === 'bloqueio_credito_oben')?.message ?? '';
    expect(msg).toContain('Colacor SC valor a confirmar');
    expect(msg).toContain('Oben R$ 150,00');
    expect(msg).not.toContain('R$ 0,00');
    expect(r.bloqueiosCredito?.[0]).toEqual(expect.objectContaining({
      vencido: null,
      pares: [
        expect.objectContaining({ company: 'colacor_sc', vencido: null }),
        expect.objectContaining({ company: 'oben', vencido: 150 }),
      ],
    }));
  });

  it.each([
    ['piso_indeterminado', 'saldo ou vencimento', 'vencido há 60+ dias'],
    ['excecao_anterior_nao_cobre_parcial', 'NOVA aprovação', 'vencido há 60+ dias no grupo'],
  ])('trava de crédito: motivo %s tem mensagem própria (não afirma atraso que o gate não comprovou)', async (motivo, contem, naoContem) => {
    const { client } = makeSupabase({
      insertId: 'so-oben',
      invokeImpl: () => ({
        data: { success: false, blocked: 'credito', gate: { vencido: null, titulos: 1, motivo, pares: [] } },
        error: null,
      }),
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    const msg = r.errors.find((e) => e.step === 'bloqueio_credito_oben')?.message ?? '';
    expect(msg).toContain('BLOQUEADO por crédito');
    expect(msg).toContain(contem);
    expect(msg).not.toContain(naoContem);
  });

  it('trava de crédito Colacor: bloqueado NÃO cria ordem de produção (o PV não existe)', async () => {
    const { client, invoke } = makeSupabase({
      insertId: 'so-col',
      invokeImpl: (body) => body.action === 'criar_pedido'
        ? { data: { success: false, blocked: 'credito', gate: { vencido: 500, titulos: 1 } }, error: null }
        : { data: { ok: true }, error: null },
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [], colacorProductItems: [colacorAcabado()], serviceItems: [] },
      subtotals: { oben: 0, colacor: 50, service: 0 },
      defaultProductionAssigneeId: 'assignee-1',
    }));
    expect(r.results).toContain('PV Colacor (bloqueado: crédito)');
    expect(r.errors.some((e) => e.step === 'bloqueio_credito_colacor')).toBe(true);
    expect(r.bloqueiosCredito?.[0]).toMatchObject({ account: 'colacor', omieCodigoCliente: 200 });
    // Invariante: sem PV não pode nascer OP de produto acabado.
    const opCalls = invoke.mock.calls.filter(
      (c) => (c[1] as { body: { action?: string } }).body.action === 'criar_ordem_producao',
    );
    expect(opCalls).toHaveLength(0);
  });

  it('gate ausente no payload (edge antigo/sucesso normal) → bloqueiosCredito vazio', async () => {
    const { client } = makeSupabase({ insertId: 'so-oben' });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.bloqueiosCredito).toEqual([]);
    expect(r.allConfirmed).toBe(true);
  });

  it('produto com preço 0 → bloqueia (validate_price) ANTES de qualquer insert/Omie', async () => {
    const { client, insert, invoke } = makeSupabase();
    const zerado = { ...obenItem(), unit_price: 0 } as ProductCartItem;
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [zerado], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 0, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(false);
    expect(r.errors[0].step).toBe('validate_price');
    // Invariante money-path: nada é inserido nem enviado ao Omie com valor zerado.
    expect(insert).not.toHaveBeenCalled();
    expect(invoke).not.toHaveBeenCalled();
  });

  it('preço negativo numa conta bloqueia o pedido INTEIRO (fail-closed, não envia a metade)', async () => {
    const { client, insert, invoke } = makeSupabase();
    const negativo = { ...colacorAcabado(), unit_price: -1 } as ProductCartItem;
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [negativo], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(false);
    expect(r.errors[0].step).toBe('validate_price');
    expect(insert).not.toHaveBeenCalled();
    expect(invoke).not.toHaveBeenCalled();
  });

  it('serviço de afiação a R$0 ("a orçar") NÃO é bloqueado pelo guard de preço', async () => {
    const { client } = makeSupabase();
    const r = await submitOrder(makeParams({
      supabase: client,
      customer: customerSintetico,
      isCustomerMode: true,                  // só itens de afiação, preço de serviço é legítimo a 0
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      subtotals: { oben: 0, colacor: 0, service: 0 },
    }));
    expect(r.errors.some((e) => e.step === 'validate_price')).toBe(false);
  });
});

describe('submitOrder — gate ATP Oben (fase 2)', () => {
  it('payload do criar_pedido Oben declara atp_capaz (capability do gate na fronteira)', async () => {
    const { client, invoke } = makeSupabase({ insertId: 'so-oben' });
    await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(invoke).toHaveBeenCalledWith('omie-vendas-sync', expect.objectContaining({
      body: expect.objectContaining({ action: 'criar_pedido', account: 'oben', atp_capaz: true }),
    }));
  });

  it('blocked:"atp" (recusa) → bloqueio nomeado, bloqueioAtp estruturado, NUNCA parece enviado', async () => {
    const { client } = makeSupabase({
      insertId: 'so-oben',
      invokeImpl: () => ({
        data: {
          success: false, blocked: 'atp', contexto: 'criacao',
          recusas: [{ omie_codigo_produto: 111, motivo: 'saldo_insuficiente', solicitado: 2, disponivel: 1 }],
        },
        error: null,
      }),
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(true);
    expect(r.results).toContain('PV Oben (bloqueado: estoque)');
    expect(r.results.some((s) => /PV Oben \d/.test(s))).toBe(false);
    expect(r.errors.some((e) => e.step === 'bloqueio_atp_oben')).toBe(true);
    expect(r.bloqueioAtp).toMatchObject({
      tipo: 'recusa',
      recusas: [{ omie_codigo_produto: 111, motivo: 'saldo_insuficiente', solicitado: 2, disponivel: 1 }],
    });
    // Bloqueio ≠ confirmação → carrinho/checkout preservados p/ decisão de backorder.
    expect(r.allConfirmed).toBe(false);
  });

  it('recusa ATP Oben NÃO derruba a conta Colacor do mesmo checkout (padrão dos bloqueios)', async () => {
    const { client } = makeSupabase({
      insertId: 'so-x',
      invokeImpl: (body) => {
        const b = body as { action?: string; account?: string };
        if (b.action === 'criar_pedido' && b.account === 'oben') {
          return {
            data: { success: false, blocked: 'atp', recusas: [{ omie_codigo_produto: 111, motivo: 'saldo_insuficiente', solicitado: 2, disponivel: 0 }] },
            error: null,
          };
        }
        return { data: { omie_numero_pedido: '777' }, error: null };
      },
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [colacorAcabado()], serviceItems: [] },
      subtotals: { oben: 20, colacor: 50, service: 0 },
      defaultProductionAssigneeId: 'assignee-1',
    }));
    expect(r.results).toContain('PV Oben (bloqueado: estoque)');
    expect(r.results.some((s) => s.includes('PV Colacor 777'))).toBe(true);
  });

  it('verificacao_indisponivel → bloqueioAtp com tipo próprio e semOverride repassado', async () => {
    const { client } = makeSupabase({
      insertId: 'so-oben',
      invokeImpl: () => ({
        data: {
          success: false, blocked: 'atp', recusas: [],
          verificacao_indisponivel: true, sem_override: false, detalhe: 'timeout ao verificar',
        },
        error: null,
      }),
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.bloqueioAtp).toMatchObject({ tipo: 'verificacao_indisponivel', semOverride: false });
    expect(r.results).toContain('PV Oben (bloqueado: estoque)');
    expect(r.allConfirmed).toBe(false);
  });

  it('atpBackorder autorizado → payload leva atp_backorder {autorizado, motivo}', async () => {
    const { client, invoke } = makeSupabase({ insertId: 'so-oben' });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
      atpBackorder: { autorizado: true, motivo: 'cliente aceita prazo de reposição' },
    }));
    expect(invoke).toHaveBeenCalledWith('omie-vendas-sync', expect.objectContaining({
      body: expect.objectContaining({
        atp_backorder: { autorizado: true, motivo: 'cliente aceita prazo de reposição' },
      }),
    }));
    expect(r.success).toBe(true);
  });

  it('modo cliente com item Oben → fail-closed ANTES de qualquer insert (anomalia, não backorder)', async () => {
    const { client, insert, invoke } = makeSupabase();
    const r = await submitOrder(makeParams({
      supabase: client,
      customer: customerSintetico,
      isCustomerMode: true,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.success).toBe(false);
    expect(r.errors[0].step).toBe('validate_atp_modo_cliente');
    expect(insert).not.toHaveBeenCalled();
    expect(invoke).not.toHaveBeenCalled();
  });

  it('blocked DESCONHECIDO do edge → fail-closed (nunca lê como sucesso — lição Codex)', async () => {
    const { client } = makeSupabase({
      insertId: 'so-oben',
      invokeImpl: () => ({ data: { success: false, blocked: 'gate_futuro_xyz' }, error: null }),
    });
    const r = await submitOrder(makeParams({
      supabase: client,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    }));
    expect(r.results.some((s) => /PV Oben \d/.test(s))).toBe(false);
    expect(r.results).toContain('PV Oben (bloqueado: gate_futuro_xyz)');
    expect(r.allConfirmed).toBe(false);
    expect(r.errors.some((e) => e.step === 'bloqueio_desconhecido_oben')).toBe(true);
  });
});

// ─── A1 (rodada 2): a OS de Afiação NÃO pode ser recriada no reenvio do MESMO envelope ───
// O Omie não deduplica a OS (cCodIntOS leva Date.now()) e o orderId nasce novo a cada chamada:
// "Tentar novamente" do ATP, backorder e reenvio após falha parcial criavam uma 2ª OS.
describe('submitOrder — OS de Afiação no reenvio (A1)', () => {
  const custAfiacao = { ...customer, codigo_cliente_afiacao: 300 } as OmieCustomer;

  it('falha parcial (Oben pendente) + reenvio com a marca → a OS é criada UMA vez só', async () => {
    const { client } = makeSupabase({
      invokeImpl: () => ({ data: null, error: { message: 'Omie fora' } }),
    });
    const marcas: Array<{ assinatura: string; numero: string | null }> = [];
    const base = {
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [serviceItem()] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
    };
    const r1 = await submitOrder(makeParams({ ...base, aoConfirmarOsAfiacao: (m) => marcas.push(m) }));
    expect(r1.allConfirmed).toBe(false);
    expect(marcas).toHaveLength(1);
    expect(marcas[0].numero).toBe('OS1');

    const r2 = await submitOrder(makeParams({ ...base, afiacaoJaEnviada: marcas[0] }));
    expect(syncOrderToOmie).toHaveBeenCalledTimes(1);
    expect(r2.results).toContain('OS OS1 (já enviada)');
  });

  it('marca de OUTRAS ferramentas → não recria nem finge "já enviada": afiacao_divergente', async () => {
    const { client } = makeSupabase();
    const r = await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      afiacaoJaEnviada: { assinatura: 'outra-ferramenta:SVC1:1', numero: 'OS9' },
    }));
    expect(syncOrderToOmie).not.toHaveBeenCalled();
    expect(r.errors.map(e => e.step)).toContain('afiacao_divergente');
    expect(r.allConfirmed).toBe(false);
  });

  it('Codex P1: forma de pagamento da Afiação mudou depois da OS → afiacao_divergente, não "já enviada"', async () => {
    const { client } = makeSupabase();
    const marcas: Array<{ assinatura: string; numero: string | null }> = [];
    const base = {
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
    };
    await submitOrder(makeParams({ ...base, aoConfirmarOsAfiacao: (m) => marcas.push(m) }));
    const r = await submitOrder(makeParams({
      ...base, afiacaoJaEnviada: marcas[0],
      payment: { parcelaOben: '1', parcelaColacor: '1', afiacaoMethod: '30dd', formasPagamentoOben: [], formasPagamentoColacor: [] },
    }));
    expect(syncOrderToOmie).toHaveBeenCalledTimes(1);
    expect(r.errors.map(e => e.step)).toContain('afiacao_divergente');
  });

  it('Codex P1: TODAS as ferramentas removidas com a OS já criada → não confirma um resumo sem a OS', async () => {
    const { client } = makeSupabase();
    const r = await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
      afiacaoJaEnviada: { assinatura: 'qualquer', numero: 'OS1' },
    }));
    expect(r.errors.map(e => e.step)).toContain('afiacao_divergente');
    expect(r.allConfirmed).toBe(false);
  });

  // ── Follow-up Codex do #4042: a confirmação se PERDE (rede/timeout) e o envelope fica sem marca ──
  it('orderId da OS = checkoutId (estável entre reenvios) + assinatura vai para a edge', async () => {
    const { client } = makeSupabase();
    const base = {
      supabase: client, customer: custAfiacao, checkoutId: 'chk-estavel',
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
    };
    await submitOrder(makeParams(base));
    await submitOrder(makeParams(base));
    const calls = vi.mocked(syncOrderToOmie).mock.calls;
    expect(calls.map(c => c[0])).toEqual(['chk-estavel', 'chk-estavel']);
    expect(typeof calls[0][5]).toBe('string');
    expect(calls[0][5]).toContain('#pg=pix');
  });

  it('marca o envelope como PENDENTE antes de chamar a edge', async () => {
    const { client } = makeSupabase();
    const ordem: string[] = [];
    vi.mocked(syncOrderToOmie).mockImplementationOnce(async () => {
      ordem.push('edge');
      return { success: true, omie_os: { nCodOS: 1, cNumOS: 'OS1' } } as never;
    });
    await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      aoIniciarOsAfiacao: () => { ordem.push('pendente'); return true; },
    }));
    expect(ordem).toEqual(['pendente', 'edge']);
  });

  it('Codex P2: a marca PENDENTE não foi gravada → a edge NÃO é chamada', async () => {
    const { client } = makeSupabase();
    const r = await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      aoIniciarOsAfiacao: () => false,
    }));
    expect(syncOrderToOmie).not.toHaveBeenCalled();
    expect(r.errors.find(e => e.step === 'sync_os_omie')?.message).toContain('nada foi enviado ao Omie');
    expect(r.allConfirmed).toBe(false);
  });

  it('Codex P1: preço da afiação mudou depois da OS confirmada → afiacao_divergente, não "já enviada"', async () => {
    const { client } = makeSupabase();
    const marcas: Array<{ assinatura: string; numero: string | null }> = [];
    const base = {
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
    };
    await submitOrder(makeParams({ ...base, aoConfirmarOsAfiacao: (m) => marcas.push(m), getServicePrice: () => 50 }));
    const r = await submitOrder(makeParams({ ...base, afiacaoJaEnviada: marcas[0], getServicePrice: () => 60 }));
    expect(syncOrderToOmie).toHaveBeenCalledTimes(1);
    expect(r.errors.map(e => e.step)).toContain('afiacao_divergente');
    expect(r.results).not.toContain('OS OS1 (já enviada)');
  });

  it('edge pede para AGUARDAR (tentativa anterior em voo) → aguardar_os_afiacao com a instrução, sem marca', async () => {
    vi.mocked(syncOrderToOmie).mockResolvedValueOnce(
      { success: false, motivo: 'aguardar', error: 'Aguarde alguns minutos e reenvie.' } as never);
    const { client } = makeSupabase();
    const marcas: unknown[] = [];
    const r = await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      aoConfirmarOsAfiacao: (m) => marcas.push(m),
    }));
    expect(marcas).toHaveLength(0);
    expect(r.errors.find(e => e.step === 'aguardar_os_afiacao')?.message).toContain('Aguarde alguns minutos');
    expect(r.allConfirmed).toBe(false);
  });

  it('edge diz que a OS foi EXCLUÍDA / o pedido mudou → afiacao_<motivo>, não confirma', async () => {
    for (const motivo of ['os_excluida', 'pedido_mudou'] as const) {
      vi.mocked(syncOrderToOmie).mockResolvedValueOnce({ success: false, motivo, error: `msg-${motivo}` } as never);
      const { client } = makeSupabase();
      const r = await submitOrder(makeParams({
        supabase: client, customer: custAfiacao,
        cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      }));
      expect(r.errors.find(e => e.step === `afiacao_${motivo}`)?.message).toBe(`msg-${motivo}`);
      expect(r.allConfirmed).toBe(false);
    }
  });

  it('edge diz que a OS foi CANCELADA no Omie → afiacao_os_cancelada com a instrução da edge', async () => {
    vi.mocked(syncOrderToOmie).mockResolvedValueOnce(
      { success: false, motivo: 'os_cancelada', omie_os: { cNumOS: 'OS5' }, error: 'A OS OS5 deste pedido foi CANCELADA no Omie — Monte um pedido novo.' } as never);
    const { client } = makeSupabase();
    const r = await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
    }));
    expect(r.errors.find(e => e.step === 'afiacao_os_cancelada')?.message).toContain('Monte um pedido novo');
    expect(r.allConfirmed).toBe(false);
  });

  it('edge reconciliou a MESMA OS (reenvio) → marca o envelope e diz "já existia"', async () => {
    vi.mocked(syncOrderToOmie).mockResolvedValueOnce(
      { success: true, reconciliada: true, conferencia: 'confere', omie_os: { nCodOS: 1, cNumOS: 'OS7' } } as never);
    const { client } = makeSupabase();
    const marcas: Array<{ numero: string | null }> = [];
    const r = await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      aoConfirmarOsAfiacao: (m) => marcas.push(m),
    }));
    expect(r.results).toContain('OS OS7 (já existia)');
    expect(marcas.map(m => m.numero)).toEqual(['OS7']);
    expect(r.allConfirmed).toBe(true);
  });

  it('edge achou a OS de OUTRO carrinho (diverge) → afiacao_divergente, sem marca', async () => {
    vi.mocked(syncOrderToOmie).mockResolvedValueOnce(
      { success: false, reconciliada: true, conferencia: 'diverge', omie_os: { nCodOS: 1, cNumOS: 'OS8' } } as never);
    const { client } = makeSupabase();
    const marcas: unknown[] = [];
    const r = await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      aoConfirmarOsAfiacao: (m) => marcas.push(m),
    }));
    expect(marcas).toHaveLength(0);
    expect(r.errors.find(e => e.step === 'afiacao_divergente')?.message).toContain('OS de Afiação OS8 já foi criada');
    expect(r.allConfirmed).toBe(false);
  });

  it('Codex P1: OS PENDENTE + todas as ferramentas removidas → não confirma o pedido por cima', async () => {
    const { client } = makeSupabase();
    const r = await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [obenItem()], colacorProductItems: [], serviceItems: [] },
      subtotals: { oben: 20, colacor: 0, service: 0 },
      afiacaoPendente: true,
    }));
    expect(syncOrderToOmie).not.toHaveBeenCalled();
    expect(r.errors.find(e => e.step === 'afiacao_inconferivel')?.message).toContain('a confirmação não chegou');
    expect(r.allConfirmed).toBe(false);
  });

  it('OS NÃO confirmada (falha no Omie) → sem marca: o reenvio deve tentar de novo', async () => {
    vi.mocked(syncOrderToOmie).mockResolvedValueOnce({ success: false, error: 'x' } as never);
    const { client } = makeSupabase();
    const marcas: unknown[] = [];
    const r = await submitOrder(makeParams({
      supabase: client, customer: custAfiacao,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      aoConfirmarOsAfiacao: (m) => marcas.push(m),
    }));
    expect(marcas).toHaveLength(0);
    expect(r.errors.map(e => e.step)).toContain('sync_os_omie');
  });
});

// ── Rodada 2, PR B (dados errados ou perdidos) ──
describe('submitOrder — B4 (a orçar) e B6 (horário da coleta)', () => {
  const soServico = (over: Partial<SubmitOrderParams> = {}) => {
    const { client } = makeSupabase();
    return makeParams({
      supabase: client,
      customer: customerSintetico,
      isCustomerMode: true,
      cart: { obenProductItems: [], colacorProductItems: [], serviceItems: [serviceItem()] },
      subtotals: { oben: 0, colacor: 0, service: 0 },
      ...over,
    });
  };

  it('B4: serviço sem preço sai null no resumo (A orçar), mas o payload da OS segue unitPrice 0', async () => {
    const r = await submitOrder(soServico({ getServicePrice: () => null }));
    expect(r.lastOrderData?.items[0].unitPrice).toBeNull();
    expect(r.lastOrderData?.itensAOrcar).toBe(1);
    const orderData = vi.mocked(syncOrderToOmie).mock.calls[0][1] as unknown as { items: Array<{ unitPrice: number }> };
    expect(orderData.items[0].unitPrice).toBe(0);
  });

  it('B4: serviço com preço segue com o preço e itensAOrcar 0', async () => {
    const r = await submitOrder(soServico({ getServicePrice: () => 45 }));
    expect(r.lastOrderData?.items[0].unitPrice).toBe(45);
    expect(r.lastOrderData?.itensAOrcar).toBe(0);
  });

  it('B6: o horário preferido vai na observação da OS (cObsOS) quando a modalidade usa endereço', async () => {
    await submitOrder(soServico({ delivery: { option: 'coleta_entrega', selectedAddress: undefined, timeSlot: 'manha' } }));
    const orderData = vi.mocked(syncOrderToOmie).mock.calls[0][1] as { notes: string };
    expect(orderData.notes.startsWith('Horário preferido: Parte da Manhã || ')).toBe(true);
  });

  it('B1: a observação do pedido vai na OS (pedido só de Afiação não a perde)', async () => {
    await submitOrder(soServico({ meta: { notes: '  Entregar no portao dos fundos ', readyByDate: '', ordemCompra: '' } }));
    const orderData = vi.mocked(syncOrderToOmie).mock.calls[0][1] as { notes: string };
    expect(orderData.notes.startsWith('Entregar no portao dos fundos || ')).toBe(true);
  });

  it('B6: balcão não leva horário (a tela nem mostra o seletor)', async () => {
    await submitOrder(soServico({ delivery: { option: 'balcao', selectedAddress: undefined, timeSlot: 'manha' } }));
    const orderData = vi.mocked(syncOrderToOmie).mock.calls[0][1] as { notes: string };
    expect(orderData.notes).not.toContain('Horário');
  });
});
