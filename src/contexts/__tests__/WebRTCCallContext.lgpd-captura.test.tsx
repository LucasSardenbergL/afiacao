/**
 * Plano 2026-12-11-telefonia-central-melhorias, Fase 2 (LGPD da captura), no contexto:
 * - 2.1 entrante segue a mesma regra da saída (desconhecido não grava; switch manda)
 * - 2.2 a transcrição só liga DEPOIS do fim do aviso LGPD
 * - 2.3 o mudo corta também o canal da vendedora na transcrição
 * - 2.5 `recorded` só vira true com conteúdo transcrito, no fim
 * - 2.6 a lente bloqueia mudo e recusa (encerrar continua livre: nunca prender áudio vivo)
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';
import type { ReactNode } from 'react';

const { sipClientMock, invokeMock, trackMock, autoGrava, transcricao } = vi.hoisted(() => ({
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
  },
}));

vi.mock('@/lib/sip/sip-client', () => ({ SipClient: vi.fn().mockImplementation(() => sipClientMock) }));
vi.mock('@/lib/invoke-function', () => ({ invokeFunction: invokeMock }));
vi.mock('@/hooks/useTranscription', () => ({
  useTranscription: (o: { enabled: boolean; sessao?: string | null }) => {
    transcricao.opts.push(o);
    return { status: 'idle' as const, turns: transcricao.turns, error: null, finalizar: async () => transcricao.turns };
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
import { mixPrerollWithMic } from '@/lib/sip/audio-preroll';
import { markRecorded, logCallStart } from '@/lib/call-log/record';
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

async function tocarEAtender(result: { current: ReturnType<typeof useWebRTCCallContext> }, opts?: { forceRecord?: boolean }) {
  await act(async () => {
    await handler('incomingCall')({ phone: '37977776666', sipCallId: 'sip-in' } as IncomingCallInfo);
  });
  await waitFor(() => expect(result.current.incomingCall?.sipCallId).toBe('sip-in'));
  await act(async () => { await result.current.acceptIncoming(opts); });
}

const ultimo = () => transcricao.opts[transcricao.opts.length - 1];

beforeEach(() => {
  vi.clearAllMocks();
  invokeMock.mockResolvedValue({ wsUri: 'wss://x', sipDomain: 'd', username: 'u', password: 'p' });
  autoGrava.valor = false;
  transcricao.turns = [];
  transcricao.opts = [];
  sipClientMock.isMuted.mockReturnValue(false);
  micTrack = { enabled: true, stop: vi.fn() };
  const fakeMic = { getTracks: () => [micTrack] } as unknown as MediaStream;
  Object.defineProperty(navigator, 'mediaDevices', { configurable: true, value: { getUserMedia: vi.fn(async () => fakeMic) } });
});

afterEach(() => {
  setLensActive(false);
  vi.useRealTimers();
});

describe('2.1 — entrante segue a regra de gravação', () => {
  it('desconhecido atendido sem opts → sem aviso e sem transcrição', async () => {
    const { result } = await montar();
    await tocarEAtender(result);
    expect(sipClientMock.acceptIncoming).toHaveBeenCalledTimes(1);
    expect(mixPrerollWithMic).not.toHaveBeenCalled();
    expect(result.current.vendorMicStream).toBeNull();
  });

  it('desconhecido com forceRecord:true → com aviso', async () => {
    const { result } = await montar();
    await tocarEAtender(result, { forceRecord: true });
    expect(mixPrerollWithMic).toHaveBeenCalledTimes(1);
  });

  it('controle: cliente conhecido sem opts → com aviso (regra automática)', async () => {
    autoGrava.valor = true;
    const { result } = await montar();
    await tocarEAtender(result);
    expect(mixPrerollWithMic).toHaveBeenCalledTimes(1);
  });

  it('cliente conhecido com forceRecord:false → sem aviso, e o opt-out é medido', async () => {
    autoGrava.valor = true;
    const { result } = await montar();
    await tocarEAtender(result, { forceRecord: false });
    expect(mixPrerollWithMic).not.toHaveBeenCalled();
    expect(trackMock).toHaveBeenCalledWith('telefonia.ligacao_gravacao_desligada', expect.objectContaining({ direcao: 'inbound' }));
  });
});

describe('2.2 — transcrição só depois do aviso', () => {
  it('com aviso de 1s: conectada ainda não transcreve; ao fim do aviso, transcreve', async () => {
    autoGrava.valor = true;
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    vi.useFakeTimers();
    act(() => { handler('stateChange')('established'); });
    expect(ultimo().enabled).toBe(false);
    act(() => { vi.advanceTimersByTime(1000); });
    expect(ultimo().enabled).toBe(true);
  });

  it('controle: sem aviso (gravação desligada) → nada a esperar', async () => {
    autoGrava.valor = true;
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888', { forceRecord: false }); });
    act(() => { handler('stateChange')('established'); });
    expect(ultimo().enabled).toBe(true);
  });

  it('a transcrição recebe a sessão (atendimento) como fronteira', async () => {
    autoGrava.valor = true;
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(ultimo().sessao).toBe(result.current.currentAtendimentoId);
    expect(ultimo().sessao).toBeTruthy();
  });
});

describe('2.3 — mudo corta também a transcrição da vendedora', () => {
  it('mutar desliga a faixa do mic cru; desmutar religa', async () => {
    autoGrava.valor = true;
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    act(() => { result.current.toggleMute(); });
    expect(sipClientMock.mute).toHaveBeenCalled();
    expect(micTrack.enabled).toBe(false);
    sipClientMock.isMuted.mockReturnValue(true);
    act(() => { result.current.toggleMute(); });
    expect(micTrack.enabled).toBe(true);
  });
});

describe('2.5 — recorded = houve conteúdo', () => {
  it('fim com turnos transcritos → markRecorded da linha da sessão', async () => {
    autoGrava.valor = true;
    const { result, rerender } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    const sid = vi.mocked(logCallStart).mock.calls[0][0].sipCallId;
    act(() => { handler('stateChange')('established'); });
    transcricao.turns = [{ id: 't1', speaker: 'cliente', text: 'oi', isFinal: true, startedAt: 1, endedAt: 2 }];
    rerender();
    act(() => { handler('stateChange')('ended'); });
    await waitFor(() => expect(markRecorded).toHaveBeenCalledWith(sid));
  });

  it('controle: fim sem turnos → markRecorded NÃO é chamado', async () => {
    autoGrava.valor = true;
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    act(() => { handler('stateChange')('established'); });
    act(() => { handler('stateChange')('ended'); });
    await new Promise((r) => setTimeout(r, 20));
    expect(markRecorded).not.toHaveBeenCalled();
  });
});

describe('2.6 — lente "Ver como" cobre mudo e recusa', () => {
  it('lente ativa → mudo e recusa não tocam o SIP', async () => {
    const { result } = await montar();
    await act(async () => {
      await handler('incomingCall')({ phone: '37977776666', sipCallId: 'sip-in' } as IncomingCallInfo);
    });
    setLensActive(true);
    act(() => { result.current.toggleMute(); });
    act(() => { result.current.rejectIncoming(); });
    expect(sipClientMock.mute).not.toHaveBeenCalled();
    expect(sipClientMock.rejectIncoming).not.toHaveBeenCalled();
  });

  it('controle: sem lente → recusa chega ao SIP', async () => {
    const { result } = await montar();
    await act(async () => {
      await handler('incomingCall')({ phone: '37977776666', sipCallId: 'sip-in' } as IncomingCallInfo);
    });
    act(() => { result.current.rejectIncoming(); });
    expect(sipClientMock.rejectIncoming).toHaveBeenCalledTimes(1);
  });
});
