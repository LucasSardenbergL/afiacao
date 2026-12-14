/**
 * Plano 2026-12-12-telefonia-fase-4-robustez, PR 4.3, no contexto:
 * - F1  a entrante toca e notifica; para ao atender/recusar/desistir; nada sob a lente
 * - C6  `interlocutor` = quem ligou, na recebida
 * - C7  a persistência espera a descarga da transcrição (`finalizar`) e usa os turnos dela
 * - C9  `makeCall` diz se o INVITE saiu
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';
import type { ReactNode } from 'react';

const { sipClientMock, invokeMock, trackMock, autoGrava, transcricao, toque } = vi.hoisted(() => ({
  toque: { tocar: vi.fn(async () => true), parar: vi.fn(), notificar: vi.fn(() => null) },
  sipClientMock: {
    connect: vi.fn(), disconnect: vi.fn(), makeCall: vi.fn(), hangUp: vi.fn(),
    on: vi.fn(), off: vi.fn(), getState: vi.fn(() => 'idle'),
    getCallDurationSeconds: vi.fn(() => 30), getQualidade: vi.fn(() => null), getConversa: vi.fn(() => ({ aceita: true, inicioMs: 1_000_000, fimMs: 1030000, duracaoSegundos: 30 })), fecharRelogio: vi.fn(), getUltimaFalha: vi.fn(() => null), mute: vi.fn(), unmute: vi.fn(),
    isMuted: vi.fn(() => false), acceptIncoming: vi.fn(), rejectIncoming: vi.fn(),
    isRegistered: vi.fn(() => true), reservarSlot: vi.fn(), definirIceServers: vi.fn(), reconectar: vi.fn(),
  },
  invokeMock: vi.fn(),
  trackMock: vi.fn(),
  autoGrava: { valor: false },
  transcricao: {
    turns: [] as unknown[],
    opts: [] as { enabled: boolean; sessao?: string | null }[],
    finalizar: vi.fn(async (_s: string | null) => [] as unknown[]),
  },
}));

vi.mock('@/lib/sip/sip-client', () => ({ SipClient: vi.fn().mockImplementation(() => sipClientMock) }));
vi.mock('@/lib/invoke-function', () => ({ invokeFunction: invokeMock }));
// F1: ControleToque é o REAL; só o som, a trava e a notificação do navegador são dublês.
vi.mock('@/lib/call/toque-entrante', async (orig) => ({
  ...(await orig<typeof import('@/lib/call/toque-entrante')>()),
  criarSomDeToque: () => ({ tocar: toque.tocar, parar: toque.parar }),
  criarTravaDeAba: () => ({ tentar: async () => true, soltar: vi.fn() }),
  notificarSistema: toque.notificar,
  abaEstaVisivel: () => false,
}));
vi.mock('@/hooks/useTranscription', () => ({
  useTranscription: (o: { enabled: boolean; sessao?: string | null }) => {
    transcricao.opts.push(o);
    return { status: 'idle' as const, turns: transcricao.turns, error: null, finalizar: transcricao.finalizar };
  },
}));
vi.mock('@/lib/call/spin/useSpinAnalysis', () => ({
  useSpinAnalysis: () => ({ status: 'idle' as const, analysis: null, error: null }),
}));
vi.mock('@/lib/sip/audio-preroll', () => ({
  mixPrerollWithMic: vi.fn(async (_u: string, mic: MediaStream) => ({ stream: mic, play: vi.fn(), close: vi.fn(), durationSeconds: 1 })),
}));
vi.mock('@/lib/analytics', () => ({ track: trackMock }));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }));
vi.mock('@/lib/call-log/recording-policy', () => ({
  resolveCallParty: vi.fn(async (raw: string) => ({
    kind: autoGrava.valor ? ('cliente' as const) : ('desconhecido' as const),
    customerUserId: autoGrava.valor ? 'cust-1' : null,
    matchConfidence: 'none' as const,
    phoneNormalized: raw.replace(/\D/g, ''),
  })),
  shouldAutoRecord: (kind: string) => kind === 'cliente',
}));
vi.mock('@/lib/call-log/record', () => ({
  logCallStart: vi.fn(async () => ({ ok: true })),
  logAnswered: vi.fn(async () => ({ ok: true })),
  logClosed: vi.fn(async () => ({ ok: true })),
  enrichCallLog: vi.fn(async () => ({ ok: true })),
  markRecorded: vi.fn(async () => ({ ok: true })),
  vincularFarmerCall: vi.fn(async () => ({ ok: true })),
  registrarQualidade: vi.fn(async () => ({ ok: true })),
}));
vi.mock('@/lib/call-session/resolve-customer', () => ({
  resolveCustomerByPhone: vi.fn(async (raw: string) => ({ customerUserId: 'cust-1', phoneDialed: raw, reconhecido: true, candidatos: 1 })),
}));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    auth: { getUser: vi.fn(async () => ({ data: { user: { id: 'vendedora-1' } } })) },
    from: vi.fn(() => ({
      insert: () => ({ select: () => ({ single: async () => ({ data: { id: 'call-1' }, error: null }) }) }),
    })),
    functions: { invoke: vi.fn(async () => ({ data: null, error: null })) },
  },
}));

import { WebRTCCallProvider } from '../WebRTCCallContext';
import { useWebRTCCallContext } from '../webrtc-call-context';
import { SipClient } from '@/lib/sip/sip-client';
import { setLensActive } from '@/lib/impersonation/lens-write-guard';
import type { IncomingCallInfo } from '@/lib/sip/types';

const wrapper = ({ children }: { children: ReactNode }) => <WebRTCCallProvider>{children}</WebRTCCallProvider>;
let micTrack: { enabled: boolean; stop: ReturnType<typeof vi.fn> };

function handler(evento: string) {
  const h = sipClientMock.on.mock.calls.find((c) => c[0] === evento)?.[1];
  expect(h, `handler '${evento}' deveria estar registrado`).toBeDefined();
  return h as (...args: unknown[]) => unknown;
}

async function montar() {
  const r = renderHook(() => useWebRTCCallContext(), { wrapper });
  await waitFor(() => expect(SipClient).toHaveBeenCalled());
  return r;
}


let playSpy: ReturnType<typeof vi.spyOn>;

beforeEach(() => {
  vi.clearAllMocks();
  invokeMock.mockResolvedValue({ wsUri: 'wss://x', sipDomain: 'd', username: 'u', password: 'p' });
  autoGrava.valor = false;
  transcricao.turns = [];
  transcricao.opts = [];
  transcricao.finalizar.mockImplementation(async () => transcricao.turns);
  micTrack = { enabled: true, stop: vi.fn() };
  const fakeMic = { getTracks: () => [micTrack] } as unknown as MediaStream;
  Object.defineProperty(navigator, 'mediaDevices', { configurable: true, value: { getUserMedia: vi.fn(async () => fakeMic) } });
  playSpy = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined);
});

afterEach(() => {
  setLensActive(false);
  playSpy.mockRestore();
});

async function tocar(result: { current: ReturnType<typeof useWebRTCCallContext> }, sipCallId = 'sip-in') {
  await act(async () => {
    await handler('incomingCall')({ phone: '37977776666', displayName: 'Marcenaria Sol', sipCallId } as IncomingCallInfo);
  });
  await waitFor(() => expect(result.current.incomingCall?.sipCallId).toBe(sipCallId));
}

describe('F1 — toque da entrante', () => {
  it('entrante no slot → toca e notifica com quem liga', async () => {
    const { result } = await montar();
    await tocar(result);
    await waitFor(() => expect(toque.tocar).toHaveBeenCalledTimes(1));
    expect(toque.notificar).toHaveBeenCalledWith('Chamada entrando', 'Marcenaria Sol');
  });

  it('para no CLIQUE de atender — antes do microfone responder', async () => {
    const { result } = await montar();
    await tocar(result);
    await waitFor(() => expect(toque.tocar).toHaveBeenCalled());
    let liberarMic: (m: MediaStream) => void = () => {};
    (navigator.mediaDevices.getUserMedia as ReturnType<typeof vi.fn>).mockImplementationOnce(
      () => new Promise<MediaStream>((r) => { liberarMic = r; }),
    );
    let atender: Promise<void> = Promise.resolve();
    act(() => { atender = result.current.acceptIncoming(); });
    await waitFor(() => expect(navigator.mediaDevices.getUserMedia).toHaveBeenCalled());
    expect(toque.parar).toHaveBeenCalled();
    await act(async () => { liberarMic({ getTracks: () => [micTrack] } as unknown as MediaStream); await atender; });
  });

  it('para ao recusar', async () => {
    const { result } = await montar();
    await tocar(result);
    await waitFor(() => expect(toque.tocar).toHaveBeenCalled());
    act(() => result.current.rejectIncoming());
    expect(toque.parar).toHaveBeenCalled();
  });

  it('para quando o cliente desiste no toque (a chamada some do slot)', async () => {
    const { result } = await montar();
    await tocar(result);
    await waitFor(() => expect(toque.tocar).toHaveBeenCalled());
    await act(async () => { await handler('incomingClosed')({ sipCallId: 'sip-in', answered: false, durationSeconds: 0 }); });
    expect(toque.parar).toHaveBeenCalled();
  });

  it('lente "Ver como": entrante chega e nada toca nem notifica', async () => {
    setLensActive(true);
    const { result } = await montar();
    await tocar(result);
    expect(toque.tocar).not.toHaveBeenCalled();
    expect(toque.notificar).not.toHaveBeenCalled();
  });
});

describe('C6 — interlocutor da ligação', () => {
  it('recebida atendida: interlocutor é quem LIGOU', async () => {
    const { result } = await montar();
    await tocar(result);
    await act(async () => { await result.current.acceptIncoming(); });
    expect(result.current.interlocutor).toEqual({ direcao: 'inbound', phone: '37977776666', nome: 'Marcenaria Sol' });
  });

  it('controle: feita → interlocutor é o número discado', async () => {
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('(37) 99999-8888'); });
    expect(result.current.interlocutor).toEqual({ direcao: 'outbound', phone: '37999998888', nome: null });
  });
});

describe('C9 — makeCall diz se a ligação saiu', () => {
  it('INVITE enviado → true', async () => {
    const { result } = await montar();
    let saiu: boolean | undefined;
    await act(async () => { saiu = await result.current.makeCall('37999998888'); });
    expect(saiu).toBe(true);
  });

  it('ramal fora → false (sem INVITE)', async () => {
    const { result } = await montar();
    sipClientMock.isRegistered.mockReturnValueOnce(false);
    let saiu: boolean | undefined;
    await act(async () => { saiu = await result.current.makeCall('37999998888'); });
    expect(saiu).toBe(false);
    expect(sipClientMock.makeCall).not.toHaveBeenCalled();
  });

  it('microfone negado → false', async () => {
    const { result } = await montar();
    (navigator.mediaDevices.getUserMedia as ReturnType<typeof vi.fn>).mockRejectedValueOnce(
      Object.assign(new Error('x'), { name: 'NotAllowedError' }),
    );
    let saiu: boolean | undefined;
    await act(async () => { saiu = await result.current.makeCall('37999998888'); });
    expect(saiu).toBe(false);
  });

  it('INVITE lança → false', async () => {
    const { result } = await montar();
    sipClientMock.makeCall.mockImplementationOnce(() => { throw new Error('boom'); });
    let saiu: boolean | undefined;
    await act(async () => { saiu = await result.current.makeCall('37999998888'); });
    expect(saiu).toBe(false);
  });

  it('lente → false', async () => {
    setLensActive(true);
    const { result } = await montar();
    let saiu: boolean | undefined;
    await act(async () => { saiu = await result.current.makeCall('37999998888'); });
    expect(saiu).toBe(false);
  });
});

describe('C7 — persistência espera a descarga da transcrição', () => {
  it('o farmer_calls leva os turnos que o finalizar devolve (inclusive o que chegou depois do fim)', async () => {
    autoGrava.valor = true;
    const { supabase } = await import('@/integrations/supabase/client');
    const insert = vi.fn(() => ({ select: () => ({ single: async () => ({ data: { id: 'call-1' }, error: null }) }) }));
    (supabase.from as ReturnType<typeof vi.fn>).mockImplementation(() => ({ insert }));
    let liberar: (t: unknown[]) => void = () => {};
    transcricao.finalizar.mockImplementationOnce(() => new Promise((r) => { liberar = r; }));
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    await act(async () => { handler('stateChange')('established'); });
    const atendimento = result.current.currentAtendimentoId;
    await act(async () => { await result.current.endCall(); });
    expect(transcricao.finalizar).toHaveBeenCalledWith(atendimento);
    expect(insert).not.toHaveBeenCalled(); // ainda descarregando
    await act(async () => {
      liberar([{ id: 't1', speaker: 'cliente', text: 'pode mandar o orçamento', isFinal: true, startedAt: 1, endedAt: 2 }]);
    });
    await waitFor(() => expect(insert).toHaveBeenCalledTimes(1));
    expect(JSON.stringify(insert.mock.calls[0])).toContain('pode mandar o orçamento');
  });

  it('controle: descarga sem turno nenhum → não grava farmer_calls', async () => {
    autoGrava.valor = true;
    const { supabase } = await import('@/integrations/supabase/client');
    const insert = vi.fn(() => ({ select: () => ({ single: async () => ({ data: { id: 'call-1' }, error: null }) }) }));
    (supabase.from as ReturnType<typeof vi.fn>).mockImplementation(() => ({ insert }));
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    await act(async () => { handler('stateChange')('established'); });
    await act(async () => { await result.current.endCall(); });
    await act(async () => { await Promise.resolve(); });
    expect(insert).not.toHaveBeenCalled();
  });
});
