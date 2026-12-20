import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { toast } from 'sonner';
import { render, screen, fireEvent, waitFor, cleanup } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter, Routes, Route } from 'react-router-dom';
import type { Tables } from '@/integrations/supabase/types';

/**
 * "Recebi N" (Recebimento 1.2): a tela manda UM evento por toque, com eventId gerado no toque e a
 * quantidade digitada (por item ou N × M por embalagem), e mostra o total que o BANCO devolveu — nunca
 * uma conta própria.
 */

type ItemRow = Tables<'nfe_recebimento_itens'>;

const NFE_ID = 'nfe-1';
const DESCRICAO = 'Verniz PU Fosco 3,6L';
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

const ITEM: ItemRow = {
  id: 'item-1',
  nfe_recebimento_id: NFE_ID,
  sequencia: 1,
  codigo_produto: 'SAY-001',
  descricao: DESCRICAO,
  ean: null,
  ncm: null,
  produto_omie_id: null,
  quantidade_nfe: 10,
  quantidade_esperada: 40,
  quantidade_conferida: 0,
  quantidade_convertida: null,
  unidade_nfe: 'UN',
  unidade_estoque: null,
  valor_unitario: null,
  valor_total: null,
  status_item: 'pendente',
  observacao_divergencia: null,
  ajuste_estoque_ok: false,
  ajuste_estoque_at: null,
  ajuste_estoque_omie_id: null,
  conversao_evidencia: null,
  conversao_id: null,
  conversao_status: null,
  created_at: '2026-10-18T12:00:00Z',
};

const NFE = {
  id: NFE_ID,
  numero_nfe: '12345',
  razao_social_emitente: 'Sayerlack Ind. e Com.',
  data_emissao: '2026-01-15',
  valor_total: 1234.56,
  status: 'em_conferencia',
  nfe_recebimento_itens: [ITEM],
  cte_associados: [],
};

type Resposta = { data: unknown; error: unknown };
let respostas: Record<string, Resposta> = {};

function encadear(tabela: string) {
  const resolver = () => Promise.resolve(respostas[tabela] ?? { data: [], error: null });
  const chain = {
    select: () => chain,
    eq: () => chain,
    in: () => chain,
    order: () => resolver(),
    maybeSingle: () => resolver(),
    single: () => resolver(),
    then: (ok: unknown, falha: unknown) => resolver().then(ok as never, falha as never),
  };
  return chain;
}

const { mutateAsync, rpc } = vi.hoisted(() => ({ mutateAsync: vi.fn(), rpc: vi.fn() }));

vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: (t: string) => encadear(t), rpc: (fn: string, args: Record<string, unknown>) => rpc(fn, args) },
}));
vi.mock('@/hooks/useOfflineMutation', () => ({
  useOfflineMutation: () => ({ mutate: vi.fn(), mutateAsync, isPending: false }),
}));
vi.mock('@/components/recebimento/LoteScannerOCR', () => ({ default: () => null }));
vi.mock('@/lib/recebimento/politica-lote', async (original) => ({
  ...(await original<typeof import('@/lib/recebimento/politica-lote')>()),
  usePoliticaLote: () => ({ data: new Map(), isLoading: false, isError: false, fetchStatus: 'idle' }),
}));

import RecebimentoConferencia from '../RecebimentoConferencia';

function renderizar() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[`/recebimento/${NFE_ID}`]}>
        <Routes>
          <Route path="/recebimento/:id" element={<RecebimentoConferencia />} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>,
  );
}

beforeEach(() => {
  respostas = { nfe_recebimentos: { data: NFE, error: null } };
  mutateAsync.mockReset();
  rpc.mockReset();
  localStorage.clear();
  rpc.mockResolvedValue({ data: null, error: null });
  // Web Locks mínimo (o jsdom não tem): fila serial por nome, como o navegador.
  const filas = new Map<string, Promise<unknown>>();
  Object.defineProperty(navigator, 'locks', {
    configurable: true,
    value: {
      request: (nome: string, fn: () => Promise<unknown>) => {
        const anterior = filas.get(nome) ?? Promise.resolve();
        const atual = anterior.then(() => fn());
        filas.set(nome, atual.catch(() => undefined));
        return atual;
      },
    },
  });
});
afterEach(() => {
  vi.restoreAllMocks();
});

describe('RecebimentoConferencia — "recebi N" vira UM evento de contagem', () => {
  it('por embalagem: 3 × 12 = 36 num evento com eventId do toque; a tela mostra o total do BANCO', async () => {
    // O banco devolve 37 (outro coletor contou 1 antes): a tela mostra 37, não 36.
    mutateAsync.mockImplementation(async () => {
      respostas = { nfe_recebimentos: { data: { ...NFE, nfe_recebimento_itens: [{ ...ITEM, quantidade_conferida: 37, status_item: 'em_conferencia' }] }, error: null } };
      return { resultado: 'registrado', quantidadeConferida: 37, statusItem: 'em_conferencia', statusNf: 'em_conferencia' };
    });
    renderizar();
    fireEvent.click(await screen.findByText(DESCRICAO));
    fireEvent.click(await screen.findByRole('button', { name: 'Por embalagem' }));
    fireEvent.change(screen.getByLabelText('Recebi (embalagens)'), { target: { value: '3' } });
    fireEvent.change(screen.getByLabelText(/por embalagem$/), { target: { value: '12' } });
    fireEvent.click(screen.getByRole('button', { name: /Confirmar 36 unidades \(3 × 12\) sem lote/ }));

    await waitFor(() => expect(mutateAsync).toHaveBeenCalledTimes(1));
    const vars = mutateAsync.mock.calls[0][0];
    expect(vars).toMatchObject({ nfeId: NFE_ID, itemId: 'item-1', quantidade: 36, embalagens: 3, unidadesPorEmbalagem: 12, lote: null });
    expect(vars.eventId).toMatch(UUID);
    expect(await screen.findByText('37', { selector: 'p.text-5xl' })).toBeInTheDocument();
  });

  it('dois toques = dois eventos (eventIds distintos); quantidade inválida não envia', async () => {
    mutateAsync.mockResolvedValue({ resultado: 'registrado', quantidadeConferida: 1, statusItem: 'em_conferencia', statusNf: 'em_conferencia' });
    renderizar();
    fireEvent.click(await screen.findByText(DESCRICAO));
    const confirmar = await screen.findByRole('button', { name: /Confirmar 1 unidade sem lote/ });
    fireEvent.click(confirmar);
    await waitFor(() => expect(mutateAsync).toHaveBeenCalledTimes(1));
    fireEvent.click(await screen.findByRole('button', { name: /Confirmar 1 unidade sem lote/ }));
    await waitFor(() => expect(mutateAsync).toHaveBeenCalledTimes(2));
    expect(mutateAsync.mock.calls[0][0].eventId).not.toBe(mutateAsync.mock.calls[1][0].eventId);

    fireEvent.change(screen.getByLabelText(/^Recebi/), { target: { value: '0' } });
    expect(screen.getByRole('button', { name: /sem lote/ })).toBeDisabled();
  });

  it('enfileirado offline (null): o contador NÃO avança', async () => {
    mutateAsync.mockResolvedValue(null);
    renderizar();
    fireEvent.click(await screen.findByText(DESCRICAO));
    fireEvent.change(await screen.findByLabelText(/^Recebi/), { target: { value: '5' } });
    fireEvent.click(screen.getByRole('button', { name: /Confirmar 5 unidades sem lote/ }));
    await waitFor(() => expect(mutateAsync).toHaveBeenCalledTimes(1));
    expect(screen.queryByText('5', { selector: 'p.text-5xl' })).toBeNull();
    expect(screen.getByText('0', { selector: 'p.text-5xl' })).toBeInTheDocument();
  });
});

describe('RecebimentoConferencia — estorno sem resposta (Codex review 1.2)', () => {
  // 5 eventos embutidos (a revisão que a tela lê junto com o total).
  const conferido = {
    ...ITEM, quantidade_esperada: 5, quantidade_conferida: 5, status_item: 'conferido',
    nfe_conferencia_eventos: [1, 2, 3, 4, 5].map((n) => ({ event_id: `e${n}` })),
  };
  const semResposta = { data: null, error: { message: 'TypeError: Failed to fetch', code: '' } };
  const anulacao = (resultado: 'aplicado' | 'anulado', qc: number) =>
    async (_fn: string, args: Record<string, unknown>) => ({
      data: { resultado, event_id: args.p_event_id, quantidade_conferida: qc, status_item: 'em_conferencia', status_nf: 'em_conferencia' },
      error: null,
    });

  async function estornarUm() {
    fireEvent.click(await screen.findByText(DESCRICAO));
    fireEvent.click(await screen.findByRole('button', { name: /Contei a mais\? Estornar/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Estornar 1' }));
  }

  it('rede cai: bloqueia finalizar, sobrevive a sair e voltar, e se resolve pela decisão TERMINAL do banco — nunca reenviando', async () => {
    respostas = { nfe_recebimentos: { data: { ...NFE, nfe_recebimento_itens: [conferido] }, error: null } };
    rpc.mockResolvedValueOnce(semResposta);
    const primeira = renderizar();
    expect(await screen.findByRole('button', { name: /Finalizar Conferência/ })).not.toBeDisabled();
    await estornarUm();
    await screen.findByRole('button', { name: /Resolver estorno/ });
    // O painel do item (Radix) deixa o fundo aria-hidden: o botão segue lá, só fora da árvore acessível.
    expect(screen.getByRole('button', { name: /Finalizar Conferência/, hidden: true })).toBeDisabled();

    // Sai da tela e volta: a pendência vem do aparelho, e finalizar continua bloqueado.
    primeira.unmount();
    renderizar();
    expect(await screen.findByRole('button', { name: /Finalizar Conferência/ })).toBeDisabled();
    fireEvent.click(await screen.findByText(DESCRICAO));
    rpc.mockImplementationOnce(anulacao('anulado', 5));
    fireEvent.click(await screen.findByRole('button', { name: /Resolver estorno/ }));
    await waitFor(() => expect(screen.queryByRole('button', { name: /Resolver estorno/ })).toBeNull());
    expect(rpc.mock.calls.map((c) => c[0])).toEqual(['registrar_contagem', 'anular_evento_pendente']);
    const [envio, anul] = rpc.mock.calls.map((c) => c[1] as Record<string, unknown>);
    expect(envio.p_quantidade).toBe(-1);
    // O estorno leva o total que a tela mostrava: o banco recusa (REC32) se ele já mudou.
    expect(envio.p_total_visto).toBe(5);
    // E o saldo do grupo escolhido que o seletor mostrava.
    expect(typeof envio.p_saldo_visto).toBe('number');
    // E a revisão (nº de eventos) lida junto com o total: sem a lista embutida, null (o banco recusa).
    expect(envio.p_revisao_vista).toBe(5);
    expect(String(envio.p_event_id)).toMatch(UUID);
    expect(anul).toEqual({ p_event_id: envio.p_event_id, p_nfe_id: NFE_ID, p_item_id: ITEM.id });

    // A decisão fica guardada até a ciência: sobrevive a sair e voltar, e bloqueia finalizar até "Entendi".
    cleanup();
    renderizar();
    expect(await screen.findByText(/foi ANULADO/)).toBeTruthy();
    expect(screen.getByRole('button', { name: /Finalizar Conferência/ })).toBeDisabled();
    fireEvent.click(screen.getByRole('button', { name: 'Entendi' }));
    await waitFor(() => expect(screen.queryByText(/foi ANULADO/)).toBeNull());
    expect(screen.getByRole('button', { name: /Finalizar Conferência/ })).not.toBeDisabled();
  });

  it('NF finalizada por outro aparelho com estorno incerto aqui: a resolução continua alcançável', async () => {
    respostas = { nfe_recebimentos: { data: { ...NFE, status: 'conferido', nfe_recebimento_itens: [conferido] }, error: null } };
    localStorage.setItem(`recebimento_estorno_incerto:${NFE.id}`, JSON.stringify({
      eventId: '00000000-0000-4000-8000-0000000000aa', nfeId: NFE.id, itemId: conferido.id, quantidade: -1,
      embalagens: null, unidadesPorEmbalagem: null, lote: null, fabricacao: null, validade: null,
      metodo: 'manual', contadoEm: '2026-12-20T10:00:00.000Z',
    }));
    renderizar();
    expect(await screen.findByRole('button', { name: /Resolver estorno/ })).toBeTruthy();
  });

  it('"Entendi" espera a trava da NF (outra aba gravando decisões)', async () => {
    respostas = { nfe_recebimentos: { data: { ...NFE, nfe_recebimento_itens: [conferido] }, error: null } };
    localStorage.setItem(`recebimento_estorno_decidido:${NFE.id}`, JSON.stringify([
      { eventId: 'a', itemId: conferido.id, resultado: 'anulado', quantidadeConferida: 5 },
    ]));
    let liberar!: () => void;
    void navigator.locks.request(`recebimento-estorno:${NFE.id}`, () => new Promise<void>((r) => { liberar = r; }));
    renderizar();
    fireEvent.click(await screen.findByRole('button', { name: 'Entendi' }));
    await new Promise((r) => setTimeout(r, 20));
    expect(localStorage.getItem(`recebimento_estorno_decidido:${NFE.id}`)).not.toBeNull();
    liberar();
    await waitFor(() => expect(localStorage.getItem(`recebimento_estorno_decidido:${NFE.id}`)).toBeNull());
  });

  it('estorno esperando a trava (outra aba com ela) já bloqueia finalizar', async () => {
    respostas = { nfe_recebimentos: { data: { ...NFE, nfe_recebimento_itens: [conferido] }, error: null } };
    // Outra aba segura a trava desta NF até liberarmos.
    let liberar!: () => void;
    void navigator.locks.request(`recebimento-estorno:${NFE.id}`, () => new Promise<void>((r) => { liberar = r; }));
    renderizar();
    expect(await screen.findByRole('button', { name: /Finalizar Conferência/ })).not.toBeDisabled();
    await estornarUm();
    await waitFor(() => expect(screen.getByRole('button', { name: /Finalizar Conferência/, hidden: true })).toBeDisabled());
    expect(rpc).not.toHaveBeenCalled();
    // Um 2º estorno não pode ser pedido (e descartado em silêncio) enquanto o 1º espera a trava.
    expect(screen.getByRole('button', { name: /Contei a mais\? Estornar/, hidden: true })).toBeDisabled();
    liberar();
    await waitFor(() => expect(rpc).toHaveBeenCalledTimes(1));
  });

  it('sem Web Locks não há estorno: nada é enviado nem reservado', async () => {
    Object.defineProperty(navigator, 'locks', { configurable: true, value: undefined });
    const toastError = vi.spyOn(toast, 'error');
    respostas = { nfe_recebimentos: { data: { ...NFE, nfe_recebimento_itens: [conferido] }, error: null } };
    renderizar();
    await estornarUm();
    await waitFor(() => expect(toastError).toHaveBeenCalled());
    expect(rpc).not.toHaveBeenCalled();
    expect(Object.keys(localStorage).filter((k) => k.startsWith('recebimento_estorno_incerto'))).toEqual([]);
  });

  it('código indeterminado (PGRST001) não encerra: o estorno fica para resolver', async () => {
    respostas = { nfe_recebimentos: { data: { ...NFE, nfe_recebimento_itens: [conferido] }, error: null } };
    rpc.mockResolvedValueOnce({ data: null, error: { message: 'database client error', code: 'PGRST001' } });
    renderizar();
    await estornarUm();
    await waitFor(() => expect(rpc).toHaveBeenCalledTimes(1));
    // Depois da RESPOSTA (o botão fica desabilitado enquanto o envio está em voo): a pendência continua.
    await waitFor(() => expect(screen.getByRole('button', { name: /Resolver estorno/ })).not.toBeDisabled());
  });

  it('recusa de negócio (REC30) encerra: nada foi gravado, sem pendência', async () => {
    respostas = { nfe_recebimentos: { data: { ...NFE, nfe_recebimento_itens: [conferido] }, error: null } };
    rpc.mockResolvedValueOnce({ data: null, error: { message: 'estorno maior', code: 'REC30' } });
    renderizar();
    await estornarUm();
    await waitFor(() => expect(rpc).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(screen.getByRole('button', { name: /Finalizar Conferência/, hidden: true })).not.toBeDisabled());
    expect(screen.queryByRole('button', { name: /Resolver estorno/ })).toBeNull();
  });

  it('falha ao resolver mantém a pendência ("não consegui" nunca vira "não aplicado")', async () => {
    respostas = { nfe_recebimentos: { data: { ...NFE, nfe_recebimento_itens: [conferido] }, error: null } };
    rpc.mockResolvedValueOnce(semResposta);
    renderizar();
    await estornarUm();
    rpc.mockResolvedValueOnce(semResposta);
    fireEvent.click(await screen.findByRole('button', { name: /Resolver estorno/ }));
    await waitFor(() => expect(rpc).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.getByRole('button', { name: /Resolver estorno/ })).not.toBeDisabled());
    expect(screen.getByRole('button', { name: /Finalizar Conferência/, hidden: true })).toBeDisabled();
  });
});
