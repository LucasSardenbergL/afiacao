// Revisão /sales, leva 4 — ações individuais da lista:
// #47 a janela do cupom/WhatsApp abre NO CLIQUE (antes do 1º await); bloqueada → aviso, sem ler nada;
//     desistência (recusa/falha) fecha a janela reservada.
// #39 o contato do cliente (RPC que grava o ledger) é lido SÓ no imprimir — nem no hover, nem no WhatsApp.
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import type { ReactNode } from 'react';
import { act, renderHook } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

const det = vi.hoisted(() => ({
  fetch: vi.fn(),
  contato: vi.fn(),
  // 2.2 · B3: a trava do recibo (gate desligado = Map vazio; o caso travado é forçado por teste).
  travas: vi.fn(async () => new Map<string, string>()),
}));
vi.mock('@/components/sales/print/travaRecibo', () => ({ travasReciboDoCupom: det.travas }));

// Fake do supabase: toda cadeia resolve vazia (a lista não importa aqui).
vi.mock('@/integrations/supabase/client', () => {
  const cadeia = (): unknown =>
    new Proxy(() => undefined, {
      get: (_alvo, prop) => {
        if (prop === 'then') return (ok: (v: unknown) => unknown) => Promise.resolve({ data: [], error: null }).then(ok);
        return () => cadeia();
      },
      apply: () => cadeia(),
    });
  return {
    supabase: {
      from: () => cadeia(),
      rpc: () => cadeia(),
      functions: { invoke: vi.fn(async () => ({ data: { logos: {} }, error: null })) },
    },
  };
});
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 'u1' }, isStaff: true, loading: false, role: 'employee' }),
}));
vi.mock('@/contexts/ImpersonationContext', () => ({
  useImpersonation: () => ({ effectiveUserId: 'u1', isImpersonating: false }),
}));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() } }));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
vi.mock('@/components/sales/print/buscarDescontosItens', () => ({ buscarDescontosItens: vi.fn(async () => new Map()) }));
vi.mock('../useSalesOrderDetail', async (original) => ({
  ...(await original<typeof import('../useSalesOrderDetail')>()),
  fetchOrderDetail: det.fetch,
  fetchContatoDoPedido: det.contato,
}));

import { toast } from 'sonner';
import { useSalesOrders } from '../useSalesOrders';
import { AVISO_JANELA_BLOQUEADA } from '../janela';
import type { OrderFeedRow } from '../types';

const LINHA = {
  origin: 'sales', id: 'p1', created_at: '2026-11-20T10:00:00Z', account: 'oben', order_number: '0001234',
  omie_pedido_id: 1, customer_user_id: 'c1', customer_name: 'ACME', item_names: ['Verniz'], item_quantity: 1,
  status: 'enviado', subtotal: 10, total: 10, origem_omie: false,
} as unknown as OrderFeedRow;

const pedido = (account = 'oben') => ({
  order: {
    id: 'p1', customer_user_id: 'c1', items: [{ descricao: 'Verniz', quantidade: 1, valor_unitario: 10, valor_total: 10 }],
    subtotal: 10, discount: 0, total: 10, status: 'enviado', notes: null, account, omie_pedido_id: 1,
    omie_numero_pedido: '0001234', created_at: '2026-11-20T10:00:00Z', customer_address: null, customer_phone: null,
    _source: 'sales',
  },
  customerName: 'ACME',
});

function janelaFalsa() {
  return {
    closed: false,
    opener: {} as unknown,
    location: { href: '' },
    close: vi.fn(),
    document: { open: vi.fn(), write: vi.fn(), close: vi.fn() },
  };
}

function montar() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const wrapper = ({ children }: { children: ReactNode }) => (
    <MemoryRouter initialEntries={['/sales']}>
      <QueryClientProvider client={qc}>{children}</QueryClientProvider>
    </MemoryRouter>
  );
  return renderHook(() => useSalesOrders(), { wrapper });
}

let abrir: ReturnType<typeof vi.fn>;
beforeEach(() => {
  det.fetch.mockReset();
  det.contato.mockReset();
  det.travas.mockReset();
  det.travas.mockImplementation(async () => new Map<string, string>());
  vi.mocked(toast.error).mockClear();
  vi.mocked(toast.warning).mockClear();
  abrir = vi.fn();
  vi.stubGlobal('open', abrir);
});
afterEach(() => {
  vi.unstubAllGlobals();
});

describe('#47 janela reservada no clique', () => {
  it('imprimir: a janela abre ANTES de qualquer leitura (ainda dentro do gesto)', async () => {
    const j = janelaFalsa();
    abrir.mockReturnValue(j);
    let liberar!: () => void;
    det.fetch.mockReturnValue(new Promise((ok) => { liberar = () => ok(pedido()); }));
    det.contato.mockResolvedValue({ endereco: 'Rua A', telefone: '48', documento: '123' });
    const { result } = montar();
    let fim!: Promise<void>;
    act(() => { fim = result.current.printOrder(LINHA); });
    // Síncrono: o open já aconteceu e o detalhe ainda não respondeu.
    expect(abrir).toHaveBeenCalledTimes(1);
    expect(abrir).toHaveBeenCalledWith('', '_blank');
    liberar();
    await act(async () => { await fim; });
    // O cupom foi escrito na MESMA janela (nenhum 2º window.open).
    expect(abrir).toHaveBeenCalledTimes(1);
    expect(j.document.write).toHaveBeenCalledWith(expect.stringContaining('ACME'));
    expect(j.close).not.toHaveBeenCalled();
  });

  it('janela bloqueada: avisa e NAO le o pedido', async () => {
    abrir.mockReturnValue(null);
    const { result } = montar();
    await act(async () => { await result.current.printOrder(LINHA); });
    await act(async () => { await result.current.handleShareOrder(LINHA); });
    expect(det.fetch).not.toHaveBeenCalled();
    expect(vi.mocked(toast.error)).toHaveBeenCalledWith(AVISO_JANELA_BLOQUEADA.titulo, expect.anything());
    expect(vi.mocked(toast.error)).toHaveBeenCalledTimes(2);
  });

  it('recusa do documento (empresa desconhecida): fecha a janela reservada', async () => {
    const j = janelaFalsa();
    abrir.mockReturnValue(j);
    det.fetch.mockResolvedValue(pedido('outra'));
    const { result } = montar();
    await act(async () => { await result.current.printOrder(LINHA); });
    expect(j.close).toHaveBeenCalledTimes(1);
    expect(vi.mocked(toast.error)).toHaveBeenCalledWith('Cupom não impresso', expect.anything());
  });

  it('falha ao ler o pedido: fecha a janela reservada', async () => {
    const j = janelaFalsa();
    abrir.mockReturnValue(j);
    det.fetch.mockRejectedValue(new Error('rede'));
    const { result } = montar();
    await act(async () => { await result.current.handleShareOrder(LINHA); });
    expect(j.close).toHaveBeenCalledTimes(1);
  });

  it('WhatsApp: a janela reservada vai ao wa.me sem referencia a nossa aba', async () => {
    const j = janelaFalsa();
    abrir.mockReturnValue(j);
    det.fetch.mockResolvedValue(pedido());
    const { result } = montar();
    await act(async () => { await result.current.handleShareOrder(LINHA); });
    expect(j.opener).toBeNull();
    expect(j.location.href.startsWith('https://wa.me/?text=')).toBe(true);
    expect(abrir).toHaveBeenCalledTimes(1);
  });
});

describe('#39 contato so no imprimir', () => {
  it('hover (prefetch) e WhatsApp NAO leem o contato; imprimir le uma vez e o cupom o leva', async () => {
    const j = janelaFalsa();
    abrir.mockReturnValue(j);
    det.fetch.mockResolvedValue(pedido());
    det.contato.mockResolvedValue({ endereco: 'Rua das Flores 10', telefone: '4899', documento: '123' });
    const { result } = montar();
    await act(async () => { result.current.prefetchDetail(LINHA); await Promise.resolve(); });
    await act(async () => { await result.current.handleShareOrder(LINHA); });
    expect(det.contato).not.toHaveBeenCalled();
    await act(async () => { await result.current.printOrder(LINHA); });
    expect(det.contato).toHaveBeenCalledTimes(1);
    expect(det.contato).toHaveBeenCalledWith('sales', 'p1', 'c1', true);
    expect(j.document.write).toHaveBeenCalledWith(expect.stringContaining('Rua das Flores 10'));
  });

  it('contato que falha: o cupom sai e a equipe e avisada (nao "sem contato" calado)', async () => {
    const j = janelaFalsa();
    abrir.mockReturnValue(j);
    det.fetch.mockResolvedValue(pedido());
    det.contato.mockRejectedValue(new Error('rpc'));
    const { result } = montar();
    await act(async () => { await result.current.printOrder(LINHA); });
    expect(j.close).not.toHaveBeenCalled();
    expect(vi.mocked(toast.warning)).toHaveBeenCalledWith('Cupom impresso sem o contato do cliente', expect.anything());
  });
});

describe('P2-2 condição de pagamento não lida (revisão /sales pós-leva 4)', () => {
  it('payload staff indisponível: NADA vai ao papel (janela fechada, contato não lido) e a equipe vê o motivo (leva 9)', async () => {
    const j = janelaFalsa();
    abrir.mockReturnValue(j);
    det.fetch.mockResolvedValue({ ...pedido(), payloadIndisponivel: true });
    det.contato.mockResolvedValue({ endereco: null, telefone: null, documento: null });
    const { result } = montar();
    await act(async () => { await result.current.printOrder(LINHA); });
    expect(j.close).toHaveBeenCalled();
    expect(det.contato).not.toHaveBeenCalled();
    expect(vi.mocked(toast.error)).toHaveBeenCalledWith('Cupom não impresso', expect.objectContaining({ description: expect.stringMatching(/condição de pagamento/) }));
  });

  it('o detalhe sem payload sai do cache: o próximo clique lê de novo', async () => {
    abrir.mockImplementation(() => janelaFalsa());
    det.fetch.mockResolvedValue({ ...pedido(), payloadIndisponivel: true });
    det.contato.mockResolvedValue({ endereco: null, telefone: null, documento: null });
    const { result } = montar();
    await act(async () => { await result.current.printOrder(LINHA); });
    await act(async () => { await result.current.printOrder(LINHA); });
    expect(det.fetch).toHaveBeenCalledTimes(2);
  });

  it('controle: payload lido não avisa e o detalhe fica em cache', async () => {
    abrir.mockImplementation(() => janelaFalsa());
    det.fetch.mockResolvedValue(pedido());
    det.contato.mockResolvedValue({ endereco: null, telefone: null, documento: null });
    const { result } = montar();
    await act(async () => { await result.current.printOrder(LINHA); });
    await act(async () => { await result.current.printOrder(LINHA); });
    expect(vi.mocked(toast.error)).not.toHaveBeenCalledWith('Cupom não impresso', expect.anything());
    expect(det.fetch).toHaveBeenCalledTimes(1);
  });
});

describe('#47 revisao adversaria', () => {
  it('janela fechada pelo usuario durante o carregamento: nao diz "impresso"', async () => {
    const j = { ...janelaFalsa(), closed: true };
    abrir.mockReturnValue(j);
    det.fetch.mockResolvedValue(pedido());
    det.contato.mockResolvedValue({ endereco: null, telefone: null, documento: null });
    const { result } = montar();
    await act(async () => { await result.current.printOrder(LINHA); });
    expect(vi.mocked(toast.error)).toHaveBeenCalledWith('Não foi possível carregar o pedido para imprimir');
  });

  it('app instalado (standalone): compartilhar abre o wa.me direto, sem reservar janela', async () => {
    vi.stubGlobal('matchMedia', (q: string) => ({ matches: q === '(display-mode: standalone)' }));
    det.fetch.mockResolvedValue(pedido());
    const { result } = montar();
    await act(async () => { await result.current.handleShareOrder(LINHA); });
    expect(abrir).toHaveBeenCalledTimes(1);
    expect(String(abrir.mock.calls[0][0]).startsWith('https://wa.me/?text=')).toBe(true);
  });
});

describe('2.2 · B3 trava do recibo no /sales (revisão independente P1-3)', () => {
  it('WhatsApp de pedido com recibo não confirmado: NÃO vai ao wa.me, fecha a janela e mostra o motivo', async () => {
    const j = janelaFalsa();
    abrir.mockReturnValue(j);
    det.fetch.mockResolvedValue(pedido());
    det.travas.mockImplementation(async () => new Map([['p1', 'Os valores do Omie e do pedido estão diferentes.']]));
    const { result } = montar();
    await act(async () => { await result.current.handleShareOrder(LINHA); });
    expect(j.location.href).toBe('');
    expect(j.close).toHaveBeenCalled();
    expect(vi.mocked(toast.error)).toHaveBeenCalledWith('Mensagem não compartilhada', { description: 'Os valores do Omie e do pedido estão diferentes.' });
  });

  it('controle: sem trava, o WhatsApp sai', async () => {
    const j = janelaFalsa();
    abrir.mockReturnValue(j);
    det.fetch.mockResolvedValue(pedido());
    const { result } = montar();
    await act(async () => { await result.current.handleShareOrder(LINHA); });
    expect(det.travas).toHaveBeenCalledWith(expect.anything(), ['p1']);
    expect(j.location.href.startsWith('https://wa.me/?text=')).toBe(true);
  });
});
