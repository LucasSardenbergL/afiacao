/**
 * A ligação que o CLIENTE encerra também vira farmer_calls.
 *
 * Antes só o botão "Encerrar" (endCall) persistia a sessão; o fim pelo lado remoto (BYE do cliente,
 * queda) passava pelo efeito terminal, que fechava só o call_log — a ligação gravada, transcrita e
 * atendida sumia do histórico comercial e o cliente seguia "nunca contatado". Arquivo próprio porque
 * precisa do supabase client simulado (o WebRTCCallContext.test.tsx roda com o real).
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';
import type { ReactNode } from 'react';

const { sipClientMock, invokeMock, insertMock, transcricao, respostaInsert, trackMock } = vi.hoisted(() => ({
  sipClientMock: {
    connect: vi.fn(),
    disconnect: vi.fn(),
    makeCall: vi.fn(),
    hangUp: vi.fn(),
    on: vi.fn(),
    off: vi.fn(),
    getState: vi.fn(() => 'idle'),
    getCallDurationSeconds: vi.fn(() => 42), getQualidade: vi.fn(() => null), getConversa: vi.fn(() => ({ aceita: true, inicioMs: 1_000_000, fimMs: 1042000, duracaoSegundos: 42 })), fecharRelogio: vi.fn(), getUltimaFalha: vi.fn(() => null),
    mute: vi.fn(),
    unmute: vi.fn(),
    isMuted: vi.fn(() => false),
    acceptIncoming: vi.fn(),
    isRegistered: vi.fn(() => true), reservarSlot: vi.fn(), definirIceServers: vi.fn(), reconectar: vi.fn(),
  },
  invokeMock: vi.fn(),
  insertMock: vi.fn(),
  transcricao: { turns: [] as unknown[] },
  respostaInsert: { atual: { data: { id: 'call-1' }, error: null } as { data: unknown; error: unknown } },
  trackMock: vi.fn(),
}));

vi.mock('@/lib/sip/sip-client', () => ({
  SipClient: vi.fn().mockImplementation(() => sipClientMock),
}));
vi.mock('@/lib/invoke-function', () => ({ invokeFunction: invokeMock }));
vi.mock('@/hooks/useTranscription', () => ({
  useTranscription: () => ({ status: 'idle' as const, turns: transcricao.turns, error: null, finalizar: async () => transcricao.turns }),
}));
vi.mock('@/lib/call/spin/useSpinAnalysis', () => ({
  useSpinAnalysis: () => ({ status: 'idle' as const, analysis: null, error: null }),
}));
// O aviso LGPD real usa AudioContext (ausente no jsdom); sem este mock o INVITE nem sairia.
vi.mock('@/lib/sip/audio-preroll', () => ({
  mixPrerollWithMic: vi.fn(async (_u: string, mic: MediaStream) => ({ stream: mic, play: vi.fn(), close: vi.fn(), durationSeconds: 1 })),
}));
vi.mock('@/lib/analytics', () => ({ track: trackMock }));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }));
vi.mock('@/lib/call-log/recording-policy', () => ({
  resolveCallParty: vi.fn(async (raw: string) => ({
    kind: 'cliente' as const,
    customerUserId: 'cust-1',
    matchConfidence: 'last8' as const,
    phoneNormalized: raw.replace(/\D/g, ''),
  })),
  shouldAutoRecord: () => true,
}));
vi.mock('@/lib/call-log/record', () => ({
  logCallStart: vi.fn(async () => {}),
  logAnswered: vi.fn(async () => {}),
  logClosed: vi.fn(async () => {}),
  enrichCallLog: vi.fn(async () => {}),
  markRecorded: vi.fn(async () => {}),
  vincularFarmerCall: vi.fn(async () => ({ ok: true })),
  registrarQualidade: vi.fn(async () => ({ ok: true })),
}));
vi.mock('@/lib/call-session/resolve-customer', () => ({
  resolveCustomerByPhone: vi.fn(async (raw: string) => ({
    customerUserId: 'cust-1',
    phoneDialed: raw.replace(/\D/g, ''),
    reconhecido: true,
    candidatos: 1,
  })),
}));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    auth: { getUser: vi.fn(async () => ({ data: { user: { id: 'vendedora-1' } } })) },
    from: vi.fn((tabela: string) => {
      if (tabela !== 'farmer_calls') throw new Error(`tabela inesperada no teste: ${tabela}`);
      return {
        insert: (payload: unknown) => {
          insertMock(payload);
          return { select: () => ({ single: async () => respostaInsert.atual }) };
        },
      };
    }),
    functions: { invoke: vi.fn(async () => ({ data: null, error: null })) },
  },
}));

import { toast } from 'sonner';
import { WebRTCCallProvider } from '../WebRTCCallContext';
import { useWebRTCCallContext } from '../webrtc-call-context';
import { resolveCustomerByPhone } from '@/lib/call-session/resolve-customer';
import { resolveCallParty } from '@/lib/call-log/recording-policy';
import { SipClient } from '@/lib/sip/sip-client';
import { vincularFarmerCall } from '@/lib/call-log/record';
import type { IncomingCallInfo } from '@/lib/sip/types';

const wrapper = ({ children }: { children: ReactNode }) => <WebRTCCallProvider>{children}</WebRTCCallProvider>;

const turnoFinal = {
  id: 't1', speaker: 'cliente' as const, text: 'pode mandar o orçamento', isFinal: true,
  startedAt: 1, endedAt: 2,
};

function handler(evento: string) {
  const h = sipClientMock.on.mock.calls.find((c) => c[0] === evento)?.[1];
  expect(h, `handler '${evento}' deveria estar registrado`).toBeDefined();
  return h as (...args: unknown[]) => unknown;
}

/** Turnos que a transcrição entrega DEPOIS de conectar (o hook real zera ao conectar e cresce). */
let conteudoDaLigacao: unknown[] = [];

/** Liga (inbound atendido = sempre grava), conecta, entrega a transcrição e devolve o hook. */
async function ligacaoAtendida() {
  const { result, rerender } = renderHook(() => useWebRTCCallContext(), { wrapper });
  await waitFor(() => expect(SipClient).toHaveBeenCalledTimes(1));
  await act(async () => {
    await handler('incomingCall')({ phone: '37977776666', sipCallId: 'sip-1' } as IncomingCallInfo);
  });
  await waitFor(() => expect(result.current.incomingCall?.sipCallId).toBe('sip-1'));
  await act(async () => {
    await result.current.acceptIncoming();
  });
  act(() => handler('stateChange')('established'));
  act(() => {
    transcricao.turns = [...conteudoDaLigacao];   // array NOVO, como o setTurns do hook real
    rerender();
  });
  return { result, rerender };
}

beforeEach(() => {
  vi.clearAllMocks();
  invokeMock.mockResolvedValue({ wsUri: 'wss://x', sipDomain: 'd', username: 'u', password: 'p' });
  transcricao.turns = [];
  conteudoDaLigacao = [turnoFinal];
  respostaInsert.atual = { data: { id: 'call-1' }, error: null };
  const fakeMic = { getTracks: () => [{ kind: 'audio', stop: vi.fn() }] } as unknown as MediaStream;
  Object.defineProperty(navigator, 'mediaDevices', {
    value: { getUserMedia: vi.fn(async () => fakeMic) },
    configurable: true,
  });
});

describe('fim da ligação pelo lado remoto', () => {
  it('o cliente desliga: a sessão gravada vira farmer_calls (uma vez)', async () => {
    await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));

    await waitFor(() => expect(insertMock).toHaveBeenCalledTimes(1));
    const payload = insertMock.mock.calls[0][0] as Record<string, unknown>;
    expect(payload.farmer_id).toBe('vendedora-1');
    expect(payload.customer_user_id).toBe('cust-1');
  });

  it('"Encerrar" + o stateChange terminal que o hangUp dispara: persiste UMA vez, não duas', async () => {
    const { result } = await ligacaoAtendida();
    await act(async () => {
      await result.current.endCall();
    });
    act(() => handler('stateChange')('ended'));

    await waitFor(() => expect(insertMock).toHaveBeenCalledTimes(1));
    // dá ao efeito terminal a chance de (indevidamente) persistir de novo
    await act(async () => { await Promise.resolve(); });
    expect(insertMock).toHaveBeenCalledTimes(1);
  });

  it('fim remoto sem transcrição nem análise: nada a persistir (regra do endCall mantida)', async () => {
    conteudoDaLigacao = [];
    await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));

    await act(async () => { await Promise.resolve(); });
    expect(insertMock).not.toHaveBeenCalled();
  });
});

describe('revisão adversária (2026-10-10): a sessão não herda nem cede conteúdo', () => {
  it('ligação seguinte que NÃO conecta não persiste a conversa da anterior (c1)', async () => {
    const { result, rerender } = await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));
    await waitFor(() => expect(insertMock).toHaveBeenCalledTimes(1));

    // B: entra, é atendida, mas cai antes de conectar. O hook de transcrição ainda guarda os turns de
    // A (só os zera ao conectar) — persistir aqui gravaria a conversa de A no cliente de B.
    await act(async () => {
      await handler('incomingCall')({ phone: '37911112222', sipCallId: 'sip-2' } as IncomingCallInfo);
    });
    await waitFor(() => expect(result.current.incomingCall?.sipCallId).toBe('sip-2'));
    await act(async () => {
      await result.current.acceptIncoming();
    });
    // pior caso: os turns velhos de A são reemitidos antes de B conectar — só a trava `estabelecida` segura
    act(() => {
      transcricao.turns = [turnoFinal];
      rerender();
    });
    act(() => handler('stateChange')('failed'));

    await act(async () => { await Promise.resolve(); });
    expect(insertMock).toHaveBeenCalledTimes(1);
  });

  it('último turno e BYE no MESMO commit: o turno entra no registro (c3)', async () => {
    conteudoDaLigacao = [];
    await ligacaoAtendida();
    act(() => {
      transcricao.turns = [turnoFinal];          // a transcrição entrega o turno...
      handler('stateChange')('ended');           // ...e o cliente desliga no mesmo lote
    });

    await waitFor(() => expect(insertMock).toHaveBeenCalledTimes(1));
    const payload = insertMock.mock.calls[0][0] as Record<string, unknown>;
    expect(JSON.stringify(payload)).toContain('pode mandar o orçamento');
  });

  it('com uma ligação em curso, "Ligar" de novo é recusado em vez de sobrescrever a sessão (c2)', async () => {
    const { result } = await ligacaoAtendida();
    await act(async () => {
      await result.current.makeCall('37933334444');
    });
    expect(sipClientMock.makeCall).not.toHaveBeenCalled();
    expect(toast.error).toHaveBeenCalledWith('Encerre a ligação atual antes de iniciar outra.');
  });

  it('ligação feita da ficha: o cliente de origem vai ao reconhecimento E à gravação (onda 2, item 9)', async () => {
    const { result, rerender } = renderHook(() => useWebRTCCallContext(), { wrapper });
    await waitFor(() => expect(SipClient).toHaveBeenCalledTimes(1));
    await act(async () => {
      await result.current.makeCall('37933334444', { clienteOrigemId: 'cli-da-ficha' });
    });
    expect(resolveCallParty).toHaveBeenCalledWith('37933334444', { clienteOrigemId: 'cli-da-ficha' });
    act(() => handler('stateChange')('established'));
    act(() => {
      transcricao.turns = [turnoFinal];
      rerender();
    });
    act(() => handler('stateChange')('ended'));
    await waitFor(() => expect(insertMock).toHaveBeenCalledTimes(1));
    expect(resolveCustomerByPhone).toHaveBeenCalledWith(expect.any(String), { clienteOrigemId: 'cli-da-ficha' });
  });

  it('ligação recebida não tem cliente de origem', async () => {
    await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));
    await waitFor(() => expect(insertMock).toHaveBeenCalledTimes(1));
    expect(resolveCustomerByPhone).toHaveBeenCalledWith(expect.any(String), { clienteOrigemId: null });
  });
});

describe('falha ao gravar farmer_calls é visível (design item 1 — antes só console.error)', () => {
  const AVISO = 'A conversa não foi salva no histórico. Registre pelo /farmer/calls e avise o gestor.';

  it('banco recusa o insert: toast com o aviso e track com o código do erro', async () => {
    respostaInsert.atual = { data: null, error: { code: '22P02', message: 'invalid input value for enum farmer_call_type' } };
    await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));

    await waitFor(() => expect(toast.error).toHaveBeenCalledWith(AVISO));
    expect(trackMock).toHaveBeenCalledWith('telefonia.registro_falhou', { motivo: 'insert', codigo: '22P02' });
  });

  it('exceção antes do insert (reconhecimento do número cai): mesmo aviso, motivo excecao', async () => {
    vi.mocked(resolveCustomerByPhone).mockRejectedValueOnce(new Error('rede caiu'));
    await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));

    await waitFor(() => expect(toast.error).toHaveBeenCalledWith(AVISO));
    expect(trackMock).toHaveBeenCalledWith('telefonia.registro_falhou', { motivo: 'excecao', codigo: 'Error' });
    expect(insertMock).not.toHaveBeenCalled();
  });

  it('insert ok: nenhum aviso de falha', async () => {
    await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));
    await waitFor(() => expect(insertMock).toHaveBeenCalledTimes(1));
    await act(async () => { await Promise.resolve(); });
    expect(toast.error).not.toHaveBeenCalledWith(AVISO);
    expect(trackMock).not.toHaveBeenCalledWith('telefonia.registro_falhou', expect.anything());
  });
});

describe('A9: a linha do call_log aponta para o farmer_calls da MESMA ligação', () => {
  it('persistiu: vincula o sip_call_id desta ligação ao id inserido', async () => {
    await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));
    await waitFor(() => expect(vincularFarmerCall).toHaveBeenCalledTimes(1));
    expect(vincularFarmerCall).toHaveBeenCalledWith('sip-1', 'call-1');
  });

  it('"Encerrar" + stateChange terminal: um insert e UM vínculo', async () => {
    const { result } = await ligacaoAtendida();
    await act(async () => { await result.current.endCall(); });
    act(() => handler('stateChange')('ended'));
    await waitFor(() => expect(vincularFarmerCall).toHaveBeenCalledTimes(1));
    await act(async () => { await Promise.resolve(); });
    expect(insertMock).toHaveBeenCalledTimes(1);
    expect(vincularFarmerCall).toHaveBeenCalledTimes(1);
  });

  it('insert recusado: não vincula a nada', async () => {
    respostaInsert.atual = { data: null, error: { code: '42501', message: 'rls' } };
    await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));
    await waitFor(() => expect(trackMock).toHaveBeenCalledWith('telefonia.registro_falhou', expect.anything()));
    expect(vincularFarmerCall).not.toHaveBeenCalled();
  });

  it('vínculo recusado (0 linhas): falha visível no ledger de falhas do histórico', async () => {
    vi.mocked(vincularFarmerCall).mockResolvedValueOnce({ ok: false, etapa: 'vincular', codigo: 'zero_linhas' });
    await ligacaoAtendida();
    act(() => handler('stateChange')('ended'));
    await waitFor(() => expect(trackMock).toHaveBeenCalledWith('telefonia.historico_falhou', { etapa: 'vincular', codigo: 'zero_linhas' }));
  });
});
