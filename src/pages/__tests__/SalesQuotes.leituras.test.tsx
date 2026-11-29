import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, waitFor, fireEvent, act } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

// Revisão final /sales (leva 6) — a tela de orçamentos:
//  P1   erro de leitura (rede/RLS) ou UM orçamento com item fora da forma virava "Nenhum orçamento
//       encontrado" + CTA "criar" → o vendedor recriava e duplicava. Agora: erro explícito, e o
//       orçamento ilegível degrada só o próprio card.
//  P2-1 conversão invalidava só ['sales-quotes'] → lista/total/detalhe de pedidos velhos por 60 s.
//  P2-2 trava de conversão por UM id: o `finally` de A reabilitava B ainda em voo.
//  P2-5 leitura sem paginação (capa de 1.000 do PostgREST) → agora pagina com ordem estável.

type Resp = { data: unknown; error: unknown };
const h = vi.hoisted(() => ({
  invoke: vi.fn(),
  toastError: vi.fn(),
  toastSuccess: vi.fn(),
  toastInfo: vi.fn(),
  quotes: [] as unknown[],
  erroLeitura: null as unknown,
  ranges: [] as Array<[number, number]>,
  orders: [] as string[],
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 'u1', email: 'staff@colacor' } }),
}));
vi.mock('sonner', () => ({
  toast: { error: h.toastError, success: h.toastSuccess, info: h.toastInfo, warning: vi.fn() },
}));
vi.mock('@/integrations/supabase/client', () => {
  const makeQuery = (table: string) => {
    const api: Record<string, unknown> = {
      select: () => api,
      eq: () => api,
      is: () => api,
      in: () => Promise.resolve({ data: [], error: null }),
      order: (col: string) => {
        if (table === 'sales_orders') h.orders.push(col);
        return api;
      },
      range: (de: number, ate: number): Promise<Resp> => {
        h.ranges.push([de, ate]);
        if (h.erroLeitura) return Promise.resolve({ data: null, error: h.erroLeitura });
        const todas = table === 'sales_orders' ? h.quotes : [];
        return Promise.resolve({ data: todas.slice(de, ate + 1), error: null });
      },
    };
    return api;
  };
  return { supabase: { from: (table: string) => makeQuery(table), functions: { invoke: h.invoke } } };
});

import SalesQuotes from '../SalesQuotes';

function quote(id: string, items: unknown = [{ omie_codigo_produto: 1001, quantidade: 1, valor_unitario: 10, descricao: `Item ${id}` }]) {
  return { id, customer_user_id: `c-${id}`, account: 'oben', status: 'orcamento', created_at: '2026-06-16T10:00:00Z', total: 10, notes: null, items };
}

function renderPage() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const invalidar = vi.spyOn(qc, 'invalidateQueries');
  render(
    <QueryClientProvider client={qc}>
      <MemoryRouter><SalesQuotes /></MemoryRouter>
    </QueryClientProvider>,
  );
  return { qc, invalidar };
}

function adiada() {
  let resolver!: (v: Resp) => void;
  const promessa = new Promise<Resp>((r) => { resolver = r; });
  return { promessa, resolver };
}

beforeEach(() => {
  h.invoke.mockReset();
  h.invoke.mockImplementation(() => Promise.resolve({ data: { success: true }, error: null }));
  h.toastError.mockClear();
  h.toastSuccess.mockClear();
  h.toastInfo.mockClear();
  h.quotes = [];
  h.erroLeitura = null;
  h.ranges = [];
  h.orders = [];
});

describe('SalesQuotes — leitura honesta (P1)', () => {
  it('erro de leitura mostra o erro, NÃO "Nenhum orçamento encontrado" nem o CTA de criar', async () => {
    h.erroLeitura = { code: '42501', message: 'permission denied' };
    renderPage();
    expect(await screen.findByText(/Não foi possível carregar os orçamentos/)).toBeTruthy();
    expect(screen.getByText(/Seu acesso não permite/)).toBeTruthy();
    expect(screen.queryByText('Nenhum orçamento encontrado')).toBeNull();
    expect(screen.queryByRole('button', { name: /Criar novo pedido/ })).toBeNull();
    expect(screen.getByRole('button', { name: /Tentar de novo/ })).toBeTruthy();
  });

  it('UM orçamento com item fora da forma degrada só o card dele; os outros continuam na tela', async () => {
    h.quotes = [quote('bom'), quote('ruim', [{ quantidade: 'x' }])];
    renderPage();
    expect(await screen.findByText(/Item bom/)).toBeTruthy();
    expect(screen.getByText(/Não foi possível ler os itens deste orçamento/)).toBeTruthy();
    const enviar = screen.getAllByRole('button', { name: /Enviar Pedido/ });
    expect(enviar).toHaveLength(2);
    // o ilegível não converte (mandaria itens vazios/errados ao Omie); o legível sim
    expect((enviar[0] as HTMLButtonElement).disabled).toBe(false);
    expect((enviar[1] as HTMLButtonElement).disabled).toBe(true);
  });

  it('lista vazia de verdade ainda mostra o vazio com o CTA', async () => {
    renderPage();
    expect(await screen.findByText('Nenhum orçamento encontrado')).toBeTruthy();
  });
});

describe('SalesQuotes — paginação (P2-5)', () => {
  it('lê em páginas com ordem estável (created_at + id), além da capa de 1.000', async () => {
    h.quotes = Array.from({ length: 1001 }, (_, i) => quote(`q${i}`));
    renderPage();
    // a 2ª página (curta) encerra; o 1.001º orçamento — que a capa de 1.000 cortava — chega à tela
    await waitFor(() => expect(h.ranges).toEqual([[0, 999], [1000, 1999]]));
    expect(await screen.findByText(/Item q1000/)).toBeTruthy();
    expect(h.orders).toContain('created_at');
    expect(h.orders).toContain('id');
  });
});

describe('SalesQuotes — conversão (P2-1, P2-2)', () => {
  it('sucesso invalida também a lista, o total e o detalhe do pedido', async () => {
    h.quotes = [quote('q1')];
    const { invalidar } = renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /Enviar Pedido/ }));
    await waitFor(() => expect(h.toastSuccess).toHaveBeenCalled());
    await waitFor(() => {
      const chaves = invalidar.mock.calls.map((c) => JSON.stringify((c[0] as { queryKey: unknown }).queryKey));
      expect(chaves).toEqual(expect.arrayContaining(['["sales-quotes"]', '["order-feed"]', '["order-feed-total"]', '["order-detail"]']));
    });
  });

  it('o fim da conversão de A não reabilita B ainda em voo', async () => {
    h.quotes = [quote('A'), quote('B')];
    const a = adiada();
    const b = adiada();
    h.invoke.mockImplementationOnce(() => a.promessa).mockImplementationOnce(() => b.promessa);
    renderPage();
    const [btnA, btnB] = await screen.findAllByRole('button', { name: /Enviar Pedido/ });
    fireEvent.click(btnA);
    await waitFor(() => expect(h.invoke).toHaveBeenCalledTimes(1));
    fireEvent.click(btnB);
    await waitFor(() => expect(h.invoke).toHaveBeenCalledTimes(2));
    await act(async () => { a.resolver({ data: { success: true }, error: null }); });
    await waitFor(() => expect(h.toastSuccess).toHaveBeenCalledTimes(1));
    const [, depoisB] = screen.getAllByRole('button', { name: /Enviar Pedido/ });
    expect((depoisB as HTMLButtonElement).disabled).toBe(true);
    await act(async () => { b.resolver({ data: { success: true }, error: null }); });
    await waitFor(() => expect((screen.getAllByRole('button', { name: /Enviar Pedido/ })[1] as HTMLButtonElement).disabled).toBe(false));
  });
});
