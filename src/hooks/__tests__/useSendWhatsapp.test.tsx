import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { ReactNode } from 'react';
import { act, fireEvent, render, renderHook, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

const invoke = vi.hoisted(() => vi.fn());
vi.mock('@/integrations/supabase/client', () => ({ supabase: { functions: { invoke } } }));
vi.mock('sonner', () => ({ toast: { error: vi.fn(), warning: vi.fn(), info: vi.fn() } }));
const auth = vi.hoisted(() => ({ user: { id: 'u1' } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));

vi.mock('@/queries/useWhatsappInbox', () => ({
  useWhatsappConversations: () => ({ data: [], isLoading: false, isError: false }),
  useWhatsappConversa: () => ({ data: undefined, isLoading: false, isError: false }),
  useWhatsappThread: () => ({ data: [], isLoading: false, isError: false }),
  useLoadOlderWhatsappMessages: () => ({ loadOlder: vi.fn(), isLoadingOlder: false, exhausted: true }),
}));
vi.mock('@/queries/useWhatsappSla', () => ({ useWhatsappSla: () => ({ data: [], isSuccess: true }) }));

import { MemoryRouter } from 'react-router-dom';
import WhatsappInbox from '@/pages/WhatsappInbox';
import { toast } from 'sonner';
import { useSendWhatsapp } from '@/hooks/useSendWhatsapp';
import { EnviosSemConfirmacao } from '@/components/whatsapp/EnviosSemConfirmacao';
import { estaEnviando, idCanonico, lerEnvios, recarregarEnvios } from '@/lib/whatsapp/envio-pendente';

const http = (corpo: unknown) => ({ data: null, error: { message: 'non-2xx', context: { json: async () => corpo } } });
const semRede = { data: null, error: { message: 'Failed to send a request', context: new TypeError('fetch') } };
const ok = { data: { ok: true, persisted: true }, error: null };
const chaves = () => invoke.mock.calls.map((c) => (c[1] as { body: { chave: string } }).body.chave);

function montar(conversa = 'c1') {
  const qc = new QueryClient();
  const wrapper = ({ children }: { children: ReactNode }) => <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
  const { result } = renderHook(() => useSendWhatsapp(conversa), { wrapper });
  return Object.assign(async (t: string) => { await act(async () => { await result.current.enviar(t); }); },
    { semEsperar: (t: string) => act(() => { void result.current.enviar(t); }) });
}

beforeEach(() => { auth.user = { id: 'u1' }; sessionStorage.clear(); recarregarEnvios(); invoke.mockReset(); vi.clearAllMocks(); });

describe('useSendWhatsapp: a chave é da intenção de envio', () => {
  it('sucesso encerra a intenção; o próximo envio igual é outra', async () => {
    invoke.mockResolvedValue(ok);
    const enviar = montar();
    await enviar('oi'); await enviar('oi');
    expect(chaves()[0]).toMatch(/^[0-9a-f-]{36}$/);
    expect(new Set(chaves()).size).toBe(2);
    expect(lerEnvios()).toEqual([]);
  });

  it('sem resposta: repetir usa a MESMA chave, mesmo depois de F5 e em outra montagem', async () => {
    invoke.mockResolvedValueOnce(semRede).mockResolvedValueOnce(ok);
    await montar()('oi');
    expect(lerEnvios()).toMatchObject([{ texto: 'oi', situacao: 'sem_resposta' }]);
    recarregarEnvios();
    await montar()('oi');
    expect(new Set(chaves()).size).toBe(1);
    expect(lerEnvios()).toEqual([]);
  });

  it('página fechada no meio do envio: a chave já estava guardada', async () => {
    invoke.mockReturnValue(new Promise(() => undefined));
    montar().semEsperar('oi');
    await waitFor(() => expect(invoke).toHaveBeenCalled());
    expect(estaEnviando('u1', 'c1', 'oi')).toBe(true);
    recarregarEnvios();
    expect(lerEnvios()).toMatchObject([{ chave: chaves()[0], situacao: 'sem_resposta' }]);
  });

  it('nada_enviado encerra a intenção: a próxima tentativa é outra chave', async () => {
    invoke.mockResolvedValueOnce(http({ error: 'window_closed', nada_enviado: true })).mockResolvedValueOnce(ok);
    const enviar = montar();
    await enviar('oi');
    expect(lerEnvios()).toMatchObject([{ texto: 'oi', situacao: 'nao_enviado' }]);
    expect(toast.error).toHaveBeenCalledWith(expect.stringContaining('Janela de 24h'));
    await enviar('oi');
    expect(new Set(chaves()).size).toBe(2);
  });

  it('send_incerto fica como incerto', async () => {
    invoke.mockResolvedValue(http({ error: 'send_incerto' }));
    await montar()('oi');
    expect(lerEnvios()).toMatchObject([{ situacao: 'incerto' }]);
  });

  it.each([['ainda em andamento', http({ error: 'em_andamento' })], ['erro sem nada_enviado', http({ error: 'reserva_nao_conferida' })], ['2xx sem ok', { data: {}, error: null }]])(
    '%s não é prova de que não saiu', async (_n, resposta) => {
      invoke.mockResolvedValue(resposta);
      await montar()('oi');
      expect(lerEnvios()).toMatchObject([{ situacao: 'sem_resposta' }]);
    });

  it('textos e conversas diferentes não dividem chave', async () => {
    invoke.mockResolvedValue(semRede);
    await montar('c1')('oi'); await montar('c1')('tchau'); await montar('c2')('oi');
    expect(new Set(chaves()).size).toBe(3);
  });

  it('enviada sem registro: o aviso fica mesmo depois do refetch', async () => {
    invoke.mockResolvedValue({ data: { ok: true, persisted: false }, error: null });
    await montar()('oi');
    recarregarEnvios();
    expect(lerEnvios()).toMatchObject([{ texto: 'oi', situacao: 'sem_historico' }]);
  });

  it('sem onde guardar a chave, não envia, e o texto não se perde', async () => {
    vi.stubGlobal('sessionStorage', { getItem: () => null, setItem: () => { throw new DOMException('x', 'QuotaExceededError'); } });
    try {
      await montar()('oi');
    } finally { vi.unstubAllGlobals(); }
    expect(invoke).not.toHaveBeenCalled();
    expect(lerEnvios()).toMatchObject([{ texto: 'oi', situacao: 'nao_enviado' }]);
  });

  it('pendências ilegíveis não são lista vazia: não envia até conseguir ler, e então usa a mesma chave', async () => {
    invoke.mockResolvedValue(semRede);
    await montar()('oi');
    const real = sessionStorage;
    vi.stubGlobal('sessionStorage', { getItem: () => { throw new DOMException('x', 'SecurityError'); }, setItem: (k: string, v: string) => real.setItem(k, v) });
    try {
      recarregarEnvios();
      await montar()('oi');
      expect(invoke).toHaveBeenCalledTimes(1);
    } finally { vi.unstubAllGlobals(); }
    await montar()('oi');
    expect(invoke).toHaveBeenCalledTimes(2);
    expect(new Set(chaves()).size).toBe(1);
  });

  it('leitura que volta não junta dois registros do mesmo texto: o desfecho cai na chave que foi ao servidor', async () => {
    invoke.mockResolvedValueOnce(http({ error: 'window_closed', nada_enviado: true })).mockResolvedValue(semRede);
    await montar()('oi');
    const real = sessionStorage;
    vi.stubGlobal('sessionStorage', { getItem: () => { throw new DOMException('x', 'SecurityError'); }, setItem: (k: string, v: string) => real.setItem(k, v) });
    try { recarregarEnvios(); await montar()('oi'); } finally { vi.unstubAllGlobals(); }
    expect(lerEnvios()).toMatchObject([{ texto: 'oi', situacao: 'nao_enviado' }]);
    await montar()('oi');
    expect(invoke).toHaveBeenCalledTimes(2);
    expect(lerEnvios()).toMatchObject([{ chave: chaves()[1], situacao: 'sem_resposta' }]);
    expect(lerEnvios()).toHaveLength(1);
  });

  // O botão Voltar devolve a página com a memória de antes; quem enviou no meio foi outra página da mesma aba.
  const OUTRA = { chave: '99999999-0000-4000-8000-000000000001', usuarioId: 'u1', conversationId: 'c1', texto: 'oi', situacao: 'enviando' };
  const outraPagina = () => sessionStorage.setItem('whatsapp-envios-pendentes', JSON.stringify([OUTRA]));

  it('página restaurada pelo Voltar: usa a chave que outra página da aba guardou', async () => {
    outraPagina();
    invoke.mockResolvedValue(semRede);
    await montar()('oi');
    expect(chaves()).toEqual([OUTRA.chave]);
  });

  it('página restaurada pelo Voltar: o aviso aparece antes de qualquer clique', () => {
    outraPagina();
    act(() => { window.dispatchEvent(new Event('pageshow')); });
    expect(lerEnvios()).toMatchObject([{ chave: OUTRA.chave, situacao: 'sem_resposta' }]);
  });

  it('o desfecho de um envio não apaga o que outra página guardou', async () => {
    invoke.mockImplementation(async () => { outraPagina(); return ok; });
    await montar()('outro texto');
    recarregarEnvios();
    expect(lerEnvios()).toMatchObject([{ chave: OUTRA.chave }]);
  });

  it('só normaliza o que o banco aceitaria como UUID', () => {
    const u = 'abcdef00-0000-4000-8000-000000000001';
    for (const ruim of [`${u}}`, `{${u}`, 'abc', u.replace('abcdef00', 'abcde-f00')]) expect(idCanonico(ruim)).toBe(ruim);
    expect(idCanonico(` {${u.toUpperCase()}} `)).toBe(u);
  });

  it('sem onde guardar, a prova de que já saiu não vira "não enviada"', async () => {
    invoke.mockResolvedValue({ data: { ok: true, persisted: false }, error: null });
    await montar()('oi');
    const real = sessionStorage;
    vi.stubGlobal('sessionStorage', { getItem: (k: string) => real.getItem(k), setItem: () => { throw new DOMException('x', 'QuotaExceededError'); } });
    try { await montar()('oi'); } finally { vi.unstubAllGlobals(); }
    expect(invoke).toHaveBeenCalledTimes(1);
    expect(lerEnvios()).toMatchObject([{ texto: 'oi', situacao: 'sem_historico' }]);
  });

  it('outro usuário na mesma aba não herda a intenção', async () => {
    invoke.mockResolvedValue(semRede);
    await montar()('oi');
    auth.user = { id: 'u2' };
    await montar()('oi');
    expect(new Set(chaves()).size).toBe(2);
  });
});

describe('EnviosSemConfirmacao', () => {
  const aviso = (p: Partial<Parameters<typeof EnviosSemConfirmacao>[0]> = {}) =>
    render(<EnviosSemConfirmacao conversationId="c1" onRepetir={vi.fn()} onEditar={vi.fn()} campoVazio {...p} />);
  const botoes = () => screen.queryAllByRole('button').map((b) => b.textContent);

  it('sem desfecho só dá para conferir: não há como jogar a chave fora', async () => {
    invoke.mockResolvedValue(http({ error: 'em_andamento' }));
    await montar('c1')('primeira'); await montar('c2')('alheia');
    const onRepetir = vi.fn();
    aviso({ onRepetir });
    expect(screen.queryByText('alheia')).toBeNull();
    expect(botoes()).toEqual(['Conferir ou enviar']);
    fireEvent.click(screen.getByRole('button'));
    expect(onRepetir.mock.calls).toEqual([['primeira']]);
  });

  it('incerto pode ser dispensado', async () => {
    invoke.mockResolvedValue(http({ error: 'send_incerto' }));
    await montar()('oi');
    aviso();
    fireEvent.click(screen.getByRole('button', { name: 'Entendi' }));
    expect(lerEnvios()).toEqual([]);
  });

  it('não enviada volta para o campo, mas nunca por cima de outro rascunho', async () => {
    invoke.mockResolvedValue(http({ error: 'window_closed', nada_enviado: true }));
    await montar()('oi');
    const onEditar = vi.fn();
    const { unmount } = aviso({ onEditar, campoVazio: false });
    expect(screen.getByRole('button', { name: 'Voltar para o campo' })).toHaveProperty('disabled', true);
    unmount();
    aviso({ onEditar });
    fireEvent.click(screen.getByRole('button', { name: 'Voltar para o campo' }));
    expect(onEditar.mock.calls).toEqual([['oi']]);
    expect(lerEnvios()).toEqual([]);
  });

  it('não mostra a mensagem de outro usuário', async () => {
    invoke.mockResolvedValue(semRede);
    await montar()('oi');
    auth.user = { id: 'u2' };
    aviso();
    expect(screen.queryByText('oi')).toBeNull();
  });
});

describe('WhatsappInbox: campo de resposta', () => {
  const C = 'abcdef00-0000-4000-8000-000000000001';
  const abrir = (conversa: string) => render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={[`/whatsapp?conversa=${conversa}`]}><WhatsappInbox /></MemoryRouter>
    </QueryClientProvider>,
  );
  const campo = () => screen.getByPlaceholderText<HTMLInputElement>('Responder…');
  const enviar = (t?: string) => {
    if (t !== undefined) fireEvent.change(campo(), { target: { value: t } });
    fireEvent.click(screen.getByRole('button', { name: 'Enviar' }));
  };

  it('mesmo texto ainda em voo: limpa o campo, e o 2º clique não vira outro envio', async () => {
    let responder: (v: unknown) => void = () => undefined;
    invoke.mockReturnValueOnce(new Promise((r) => { responder = r; })).mockResolvedValue(ok);
    abrir(C);
    enviar('oi');
    await waitFor(() => expect(invoke).toHaveBeenCalledTimes(1));
    enviar('oi');
    expect(campo().value).toBe('');
    await act(async () => { responder(ok); });
    await waitFor(() => expect(lerEnvios()).toEqual([]));
    enviar();
    await act(async () => { await Promise.resolve(); });
    expect(invoke).toHaveBeenCalledTimes(1);
  });

  it.each([C.toUpperCase(), C.replace(/-/g, ''), `{${C}}`])('endereço %s é a mesma conversa', async (grafia) => {
    invoke.mockResolvedValue(semRede);
    abrir(grafia);
    enviar('oi');
    await waitFor(() => expect(lerEnvios()).toMatchObject([{ conversationId: C, situacao: 'sem_resposta' }]));
  });

  it('conferir limpa o mesmo texto redigitado, e só ele', async () => {
    invoke.mockResolvedValue(semRede);
    abrir(C);
    enviar('oi');
    const conferir = async () => fireEvent.click(await screen.findByRole('button', { name: 'Conferir ou enviar' }));
    await screen.findByRole('button', { name: 'Conferir ou enviar' });
    fireEvent.change(campo(), { target: { value: 'outra coisa' } });
    await conferir();
    expect(campo().value).toBe('outra coisa');
    fireEvent.change(campo(), { target: { value: 'oi' } });
    await conferir();
    expect(campo().value).toBe('');
  });

  it('dois envios seguidos recusados: nenhum texto se perde', async () => {
    invoke.mockResolvedValue(http({ error: 'window_closed', nada_enviado: true }));
    abrir(C);
    enviar('A'); enviar('B');
    await waitFor(() => expect(lerEnvios()).toMatchObject([{ texto: 'A', situacao: 'nao_enviado' }, { texto: 'B', situacao: 'nao_enviado' }]));
  });

  const voltarDoNavegador = () => act(() => { window.dispatchEvent(Object.assign(new Event('pageshow'), { persisted: true })); });

  it('inbox restaurado pelo Voltar: o texto que ficou no campo não sai', async () => {
    invoke.mockResolvedValueOnce(semRede).mockResolvedValue(ok);
    abrir(C);
    enviar('oi');
    await screen.findByRole('button', { name: 'Conferir ou enviar' });
    fireEvent.change(campo(), { target: { value: 'oi' } });
    sessionStorage.clear(); // outra página da aba conferiu e enviou
    voltarDoNavegador(); // o jsdom não recarrega: fica o instante antes da recarga
    enviar();
    await act(async () => { await Promise.resolve(); });
    expect(invoke).toHaveBeenCalledTimes(1);
  });

  it('fora do inbox, voltar não bloqueia nem recarrega', async () => {
    invoke.mockResolvedValue(ok);
    abrir(C).unmount();
    voltarDoNavegador();
    await montar()('oi');
    expect(invoke).toHaveBeenCalledTimes(1);
  });
});
