import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, waitFor, fireEvent } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

// Money-path (P0-B): a conversão orçamento→pedido (SalesQuotes.convertToOrder) NÃO resolve mais o
// código Omie no cliente — a identidade AUTORITATIVA é derivada na FRONTEIRA (edge criar_pedido) a
// partir do documento do pedido. convertToOrder manda só sales_order_id + account + items (sem
// código), awaita o edge e, no SUCESSO, não regrava status nenhum: o 'enviado' que a edge grava tira a
// linha da lista e mantém a venda no universo (spec 2026-10-05); o fail-closed do edge deixa o orçamento
// intacto. Isso DESTRAVA a conversão OBEN (o espelho omie_clientes tem 0 linhas oben, que antes
// fail-closava toda conversão oben). Estes testes provam o novo contrato.

interface FakeOmieRow {
  user_id: string;
  empresa_omie: string;
  omie_codigo_cliente: number;
  omie_codigo_vendedor: number | null;
}

const h = vi.hoisted(() => ({
  invoke: vi.fn((): Promise<{ data: unknown; error: { message: string } | null }> =>
    Promise.resolve({ data: { success: true }, error: null })),
  updateSalesOrder: vi.fn(),
  toastError: vi.fn(),
  toastSuccess: vi.fn(),
  toastInfo: vi.fn(),
  quotes: [] as unknown[],
  omieClientes: [] as FakeOmieRow[],
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 'u1', email: 'staff@colacor' } }),
}));
vi.mock('sonner', () => ({
  toast: { error: h.toastError, success: h.toastSuccess, info: h.toastInfo },
}));

// Mock FIEL: o resolvedor de `omie_clientes` respeita os filtros `.eq()` encadeados e a UNIQUE
// (user_id, empresa_omie). maybeSingle() com >1 linha devolve erro (como o PostgREST real). É o
// que expõe o bug: sem `.eq('empresa_omie', account)`, a query casa por user_id e devolve a linha
// de OUTRA conta.
vi.mock('@/integrations/supabase/client', () => {
  const makeQuery = (table: string) => {
    const eqFilters: Record<string, unknown> = {};
    const api: Record<string, unknown> = {
      select: () => api,
      eq: (col: string, val: unknown) => {
        eqFilters[col] = val;
        return api;
      },
      in: () => Promise.resolve({ data: [], error: null }),
      // a lista de orçamentos esconde o apagado (`.is('deleted_at', null)`) — passa adiante
      is: () => api,
      // a lista pagina (fetchAllPages): `.order().order().range(de, ate)`; página além do fim = []
      order: () => api,
      range: (de: number) =>
        Promise.resolve({ data: table === 'sales_orders' && de === 0 ? h.quotes : [], error: null }),
      maybeSingle: () => {
        if (table !== 'omie_clientes') return Promise.resolve({ data: null, error: null });
        const matches = h.omieClientes.filter((r) =>
          Object.entries(eqFilters).every(([k, v]) => (r as unknown as Record<string, unknown>)[k] === v),
        );
        if (matches.length > 1) {
          return Promise.resolve({ data: null, error: { message: 'multiple rows', code: 'PGRST116' } });
        }
        return Promise.resolve({ data: matches[0] ?? null, error: null });
      },
      update: (payload: unknown) => {
        if (table === 'sales_orders') h.updateSalesOrder(payload);
        return { eq: () => Promise.resolve({ error: null }) };
      },
      delete: () => ({ eq: () => ({ select: () => Promise.resolve({ data: [{ id: "x" }], error: null }) }) }),
    };
    return api;
  };
  return { supabase: { from: (table: string) => makeQuery(table), functions: { invoke: h.invoke } } };
});

import SalesQuotes from '../SalesQuotes';

function makeQuote(account: string) {
  return {
    id: 'q1',
    customer_user_id: 'c1',
    account,
    status: 'orcamento',
    created_at: '2026-06-16T10:00:00Z',
    total: 100,
    notes: null,
    items: [{ omie_codigo_produto: 1001, quantidade: 1, valor_unitario: 10, descricao: 'Disco de Corte 7"' }],
  };
}

function renderPage() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(
    <QueryClientProvider client={qc}>
      <MemoryRouter>
        <SalesQuotes />
      </MemoryRouter>
    </QueryClientProvider>,
  );
}

async function clickEnviar() {
  // O botão só existe DEPOIS que a query de orçamentos resolve (antes disso a tela é <Skeleton>),
  // então este findBy é uma espera real, não um getBy disfarçado. Quem governa o teto aqui é o
  // `asyncUtilTimeout` (src/test/setup.ts), NÃO o timeout do `it` — não re-adicione `it(..., N)`
  // aqui achando que compra folga para esta linha: não compra, e foi o que mascarou o flake.
  const btn = await screen.findByRole('button', { name: /Enviar Pedido/i });
  fireEvent.click(btn);
}

beforeEach(() => {
  h.invoke.mockClear();
  h.updateSalesOrder.mockClear();
  h.toastError.mockClear();
  h.toastSuccess.mockClear();
  h.toastInfo.mockClear();
  h.omieClientes = [];
});

describe('SalesQuotes — conversão de orçamento deriva a identidade na FRONTEIRA (edge), P0-B money-path', () => {
  it('leva 6 P2-A: a data do orçamento sai no relógio de SÃO PAULO (10:00Z = 07:00), não no do navegador', async () => {
    h.quotes = [makeQuote('oben')];
    renderPage();
    expect(await screen.findByText(/^16\/06\/2026 às 07:00 · /)).toBeTruthy();
  });

  it('destrava OBEN: envia ao edge SEM codigo_cliente (o edge deriva do documento) e, no sucesso, NÃO regrava o status', async () => {
    h.quotes = [makeQuote('oben')];
    // Espelho SEM linha oben (0 hoje) — antes isto fail-closava TODA conversão oben. Agora o edge deriva.
    renderPage();
    await clickEnviar();
    await waitFor(() => expect(h.invoke).toHaveBeenCalled());
    const body = (h.invoke.mock.calls[0] as unknown as [string, { body: Record<string, unknown> }])[1].body;
    expect(body.action).toBe('criar_pedido');
    expect(body.account).toBe('oben');
    expect(body.sales_order_id).toBe('q1');
    // NÃO manda código: a identidade autoritativa é derivada no edge (não confia no espelho parcial).
    expect(body.codigo_cliente).toBeUndefined();
    expect(body.codigo_vendedor).toBeUndefined();
    // Sucesso do edge → toast de sucesso e NENHUM update: o 'enviado' da edge é o estado final
    // (regravar 'rascunho' tirava a venda do universo canônico — spec 2026-10-05 §3.4).
    await waitFor(() => expect(h.toastSuccess).toHaveBeenCalled());
    expect(h.updateSalesOrder).not.toHaveBeenCalled();
  });

  it('edge fail-closed (identidade não provada) → toast de erro e NÃO marca rascunho (sem status órfão)', async () => {
    h.quotes = [makeQuote('oben')];
    h.invoke.mockResolvedValueOnce({ data: null, error: { message: 'identidade não provada' } });
    renderPage();
    await clickEnviar();
    await waitFor(() => expect(h.toastError).toHaveBeenCalled());
    // Orçamento intacto p/ retry: a falha do edge não pode deixar o status órfão em 'rascunho'.
    expect(h.updateSalesOrder).not.toHaveBeenCalled();
  });

  it('escrita INDETERMINADA no Omie → o toast mostra o aviso do CORPO ("PODE ter gravado"), não o "non-2xx" genérico (M-33 p3)', async () => {
    h.quotes = [makeQuote('oben')];
    // Forma real do supabase-js num 500: `message` genérico, texto da edge no corpo (`context`).
    const corpo = {
      error: 'OMIE_ESCRITA_INDETERMINADA (oben): IncluirPedido sem resposta dentro do teto da chamada — o Omie PODE ter gravado; confira no Omie antes de repetir',
    };
    const erro = {
      message: 'Edge Function returned a non-2xx status code',
      context: new Response(JSON.stringify(corpo), { status: 500 }),
    };
    h.invoke.mockResolvedValueOnce({ data: null, error: erro as { message: string } });
    renderPage();
    await clickEnviar();
    await waitFor(() => expect(h.toastError).toHaveBeenCalled());
    const texto = String((h.toastError.mock.calls[0] as unknown[])[0]);
    expect(texto).toContain('PODE ter gravado');
    expect(texto).not.toContain('non-2xx');
    expect(h.updateSalesOrder).not.toHaveBeenCalled();
  });

  it('orçamento mudou depois que a tela o leu (claim conferido, edge v1.53) → toast próprio, sem sucesso', async () => {
    h.quotes = [makeQuote('oben')];
    // A edge LANÇA com a marca estável (caller antigo leria `blocked` desconhecido como sucesso).
    const corpo = { error: 'Envio recusado [pedido_alterado]: o pedido q1 foi alterado (em outra aba ou por outra pessoa)' };
    const erro = { message: 'Edge Function returned a non-2xx status code', context: new Response(JSON.stringify(corpo), { status: 500 }) };
    h.invoke.mockResolvedValueOnce({ data: null, error: erro as { message: string } });
    renderPage();
    await clickEnviar();
    await waitFor(() => expect(h.toastError).toHaveBeenCalledWith(
      'Conversão recusada: o orçamento mudou',
      expect.objectContaining({ description: expect.stringContaining('Esta tentativa NÃO enviou nada ao Omie') }),
    ));
    expect(h.toastSuccess).not.toHaveBeenCalled();
    expect(h.updateSalesOrder).not.toHaveBeenCalled();
  });

  it('edge bloqueou por crédito → aviso e NÃO marca rascunho (não foi criado PV)', async () => {
    h.quotes = [makeQuote('colacor')];
    h.invoke.mockResolvedValueOnce({ data: { blocked: 'credito' }, error: null });
    renderPage();
    await clickEnviar();
    await waitFor(() => expect(h.invoke).toHaveBeenCalled());
    expect(h.updateSalesOrder).not.toHaveBeenCalled();
    expect(h.toastSuccess).not.toHaveBeenCalled();
  });
});
