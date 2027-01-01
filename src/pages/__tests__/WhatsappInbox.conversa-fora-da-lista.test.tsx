import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/** A conversa aberta por link pode não estar entre as 200 da lista: a faixa do cliente não pode sumir calada. */
type Resposta = { data: unknown; error: { message: string } | null };
const h = vi.hoisted(() => ({ avulsa: vi.fn(), faixa: vi.fn() }));

vi.mock('@/integrations/supabase/client', () => {
  const canal = { on: () => canal, subscribe: () => canal };
  const from = () => {
    const q: Record<string, unknown> = {};
    for (const m of ['select', 'order', 'limit', 'eq', 'lt', 'range', 'in']) q[m] = () => q;
    q.single = () => h.avulsa() as Promise<Resposta>;
    q.then = (ok: (r: Resposta) => unknown) => Promise.resolve({ data: [], error: null }).then(ok);
    return q;
  };
  return { supabase: { from, rpc: from, channel: () => canal, removeChannel: () => undefined } };
});
vi.mock('@/components/whatsapp/ClienteDaConversa', () => ({
  ClienteDaConversa: (p: { conversaId: string; clienteId: string | null }) => {
    h.faixa(p.conversaId, p.clienteId);
    return <div data-testid="faixa" />;
  },
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 'u1' } }) }));

import WhatsappInbox from '../WhatsappInbox';

const montar = (url: string, qc = new QueryClient({ defaultOptions: { queries: { retry: false } } })) => render(
  <QueryClientProvider client={qc}>
    <MemoryRouter initialEntries={[url]}><WhatsappInbox /></MemoryRouter>
  </QueryClientProvider>,
);

describe('conversa aberta fora da lista', () => {
  beforeEach(() => vi.clearAllMocks());

  it('busca a conversa por id e mostra a faixa do cliente', async () => {
    h.avulsa.mockResolvedValue({ data: { id: 'c201', customer_user_id: 'u9' }, error: null });
    montar('/?conversa=c201');
    expect(await screen.findByTestId('faixa')).toBeInTheDocument();
    expect(h.faixa).toHaveBeenCalledWith('c201', 'u9');
  });

  it('falha na busca vira aviso, não silêncio', async () => {
    h.avulsa.mockResolvedValue({ data: null, error: { message: 'fora do ar' } });
    montar('/?conversa=c201');
    expect(await screen.findByText(/Não consegui conferir o cliente desta conversa/)).toBeInTheDocument();
    expect(screen.queryByTestId('faixa')).toBeNull();
  });

  it('falha ao atualizar avisa mesmo com o dado antigo em memória', async () => {
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    h.avulsa.mockResolvedValueOnce({ data: { id: 'c201', customer_user_id: 'u9' }, error: null });
    montar('/?conversa=c201', qc);
    await screen.findByTestId('faixa');
    h.avulsa.mockResolvedValue({ data: null, error: { message: 'fora do ar' } });
    await qc.invalidateQueries({ queryKey: ['whatsapp', 'conversations'] });
    expect(await screen.findByText(/Não consegui conferir o cliente desta conversa/)).toBeInTheDocument();
  });

  it('sem conversa aberta não busca nada', async () => {
    montar('/');
    await waitFor(() => expect(screen.getByText('Sem conversas')).toBeInTheDocument());
    expect(h.avulsa).not.toHaveBeenCalled();
  });
});
