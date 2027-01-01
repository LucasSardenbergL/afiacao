import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { ReactNode } from 'react';
import { act, fireEvent, render, renderHook, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

const invoke = vi.hoisted(() => vi.fn());
vi.mock('@/integrations/supabase/client', () => ({ supabase: { functions: { invoke } } }));
vi.mock('sonner', () => ({ toast: { error: vi.fn(), warning: vi.fn() } }));

import { toast } from 'sonner';
import { useSendWhatsapp } from '@/hooks/useSendWhatsapp';
import { EnviosSemConfirmacao } from '@/components/whatsapp/EnviosSemConfirmacao';
import { estaEnviando, lerEnvios, recarregarEnvios } from '@/lib/whatsapp/envio-pendente';

const http = (corpo: unknown) => ({ data: null, error: { message: 'non-2xx', context: { json: async () => corpo } } });
const semRede = { data: null, error: { message: 'Failed to send a request', context: new TypeError('fetch') } };
const ok = { data: { ok: true, persisted: true }, error: null };
const chaves = () => invoke.mock.calls.map((c) => (c[1] as { body: { chave: string } }).body.chave);

function montar(conversa = 'c1') {
  const qc = new QueryClient();
  const wrapper = ({ children }: { children: ReactNode }) => <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
  const { result } = renderHook(() => useSendWhatsapp(conversa), { wrapper });
  return Object.assign(async (t: string) => { await act(async () => { await result.current.mutateAsync(t).catch(() => undefined); }); },
    { semEsperar: (t: string) => act(() => { result.current.mutate(t); }) });
}

beforeEach(() => { sessionStorage.clear(); recarregarEnvios(); invoke.mockReset(); vi.clearAllMocks(); });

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
    expect(estaEnviando('c1', 'oi')).toBe(true);
    recarregarEnvios();
    expect(lerEnvios()).toMatchObject([{ chave: chaves()[0], situacao: 'sem_resposta' }]);
  });

  it('nada_enviado encerra a intenção: a próxima tentativa é outra chave', async () => {
    invoke.mockResolvedValueOnce(http({ error: 'window_closed', nada_enviado: true })).mockResolvedValueOnce(ok);
    const enviar = montar();
    await enviar('oi');
    expect(lerEnvios()).toEqual([]);
    expect(toast.error).toHaveBeenCalledWith(expect.stringContaining('Janela de 24h'));
    await enviar('oi');
    expect(new Set(chaves()).size).toBe(2);
  });

  it.each(['send_incerto', 'texto_em_duvida'])('%s fica como incerto', async (error) => {
    invoke.mockResolvedValue(http({ error }));
    await montar()('oi');
    expect(lerEnvios()).toMatchObject([{ situacao: 'incerto' }]);
  });

  it.each([['erro sem nada_enviado', http({ error: 'reserva_nao_conferida' })], ['2xx sem ok', { data: null, error: null }]])(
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
});

describe('EnviosSemConfirmacao', () => {
  it('mostra só os da conversa; sem resposta oferece repetir, incerto só conferir', async () => {
    invoke.mockResolvedValueOnce(semRede).mockResolvedValueOnce(http({ error: 'send_incerto' })).mockResolvedValueOnce(semRede);
    await montar('c1')('primeira'); await montar('c1')('segunda'); await montar('c2')('alheia');
    const onRepetir = vi.fn();
    render(<EnviosSemConfirmacao conversationId="c1" onRepetir={onRepetir} />);
    expect(screen.queryByText('alheia')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Tentar de novo' }));
    expect(onRepetir.mock.calls).toEqual([['primeira']]);
    fireEvent.click(screen.getByRole('button', { name: 'Já conferi' }));
    expect(screen.queryByText('segunda')).toBeNull();
    expect(screen.getByText('primeira')).toBeTruthy();
  });
});
