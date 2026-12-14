/**
 * Fase 7 · PR 7.2 (plano 2026-12-13-telefonia-fase-7-infra, F3) — credencial TURN no contexto:
 * - a edge `telefonia-turn-creds` é buscada no boot SEM bloquear o registro do ramal;
 * - antes de ligar/atender, a lista vai para `SipClient.definirIceServers`;
 * - edge dormente (503), lenta ou quebrada → a ligação segue com STUN e `turn_indisponivel` sai UMA vez;
 * - ICE 'failed' → `telefonia.ice_falhou`.
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';
import type { ConversaSip } from '@/lib/sip/types';
import type { ReactNode } from 'react';

const { sipClientMock, invokeMock, trackMock, edgeInvoke } = vi.hoisted(() => ({
  sipClientMock: {
    connect: vi.fn(), disconnect: vi.fn(), makeCall: vi.fn(), hangUp: vi.fn(),
    on: vi.fn(), off: vi.fn(), getState: vi.fn(() => 'idle'),
    getCallDurationSeconds: vi.fn(() => 0), getQualidade: vi.fn(() => null),
    getConversa: vi.fn((): ConversaSip => ({ aceita: false, inicioMs: null, fimMs: null, duracaoSegundos: null })),
    fecharRelogio: vi.fn(), getUltimaFalha: vi.fn(() => null), mute: vi.fn(), unmute: vi.fn(),
    isMuted: vi.fn(() => false), acceptIncoming: vi.fn(), rejectIncoming: vi.fn(),
    isRegistered: vi.fn(() => true), reservarSlot: vi.fn(), reconectar: vi.fn(),
    definirIceServers: vi.fn(),
  },
  invokeMock: vi.fn(),
  trackMock: vi.fn(),
  edgeInvoke: vi.fn(),
}));

vi.mock('@/lib/sip/sip-client', () => ({ SipClient: vi.fn().mockImplementation(() => sipClientMock) }));
vi.mock('@/lib/invoke-function', () => ({ invokeFunction: invokeMock }));
vi.mock('@/hooks/useTranscription', () => ({
  useTranscription: () => ({ status: 'idle' as const, turns: [], error: null, finalizar: async () => [] }),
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
    kind: 'desconhecido' as const, customerUserId: null, matchConfidence: 'none' as const, phoneNormalized: raw.replace(/\D/g, ''),
  })),
  shouldAutoRecord: () => false,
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
  resolveCustomerByPhone: vi.fn(async (raw: string) => ({ customerUserId: null, phoneDialed: raw, reconhecido: false, candidatos: 0 })),
}));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    auth: { getUser: vi.fn(async () => ({ data: { user: { id: 'vendedora-1' } } })) },
    from: vi.fn(() => ({
      insert: () => ({ select: () => ({ single: async () => ({ data: { id: 'call-1' }, error: null }) }) }),
    })),
    functions: { invoke: edgeInvoke },
  },
}));

import { WebRTCCallProvider } from '../WebRTCCallContext';
import { useWebRTCCallContext } from '../webrtc-call-context';
import { SipClient } from '@/lib/sip/sip-client';
import type { IncomingCallInfo } from '@/lib/sip/types';

const wrapper = ({ children }: { children: ReactNode }) => <WebRTCCallProvider>{children}</WebRTCCallProvider>;

const TURN: RTCIceServer[] = [
  { urls: ['stun:stun.cloudflare.com:3478'] },
  { urls: ['turns:turn.cloudflare.com:443?transport=tcp'], username: 'u', credential: 'c' },
];
const okEdge = (horas: number) => ({
  data: { ok: true, iceServers: TURN, expiraEm: new Date(Date.now() + horas * 3_600_000).toISOString() },
  error: null,
});
const dormente = () => ({ data: null, error: { name: 'FunctionsHttpError', context: { status: 503 } } });

function handler(evento: string) {
  const h = sipClientMock.on.mock.calls.find((c) => c[0] === evento)?.[1];
  expect(h, `handler '${evento}' deveria estar registrado`).toBeDefined();
  return h as (...args: unknown[]) => unknown;
}

async function montar() {
  const r = renderHook(() => useWebRTCCallContext(), { wrapper });
  await waitFor(() => expect(sipClientMock.connect).toHaveBeenCalled());
  return r;
}

const turnIndisponivel = () => trackMock.mock.calls.filter((c) => c[0] === 'telefonia.turn_indisponivel');

let playSpy: ReturnType<typeof vi.spyOn>;

beforeEach(() => {
  vi.clearAllMocks();
  invokeMock.mockResolvedValue({ wsUri: 'wss://x', sipDomain: 'd', username: 'u', password: 'p' });
  edgeInvoke.mockImplementation(async () => dormente());
  const fakeMic = { getTracks: () => [{ enabled: true, stop: vi.fn() }] } as unknown as MediaStream;
  Object.defineProperty(navigator, 'mediaDevices', { configurable: true, value: { getUserMedia: vi.fn(async () => fakeMic) } });
  playSpy = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined);
});

afterEach(() => {
  playSpy.mockRestore();
});

describe('Fase 7 · PR 7.2 — credencial TURN no WebRTCCallContext', () => {
  it('boot: busca a credencial na edge telefonia-turn-creds sem segurar o registro do ramal', async () => {
    let responder: (v: unknown) => void = () => {};
    edgeInvoke.mockImplementation(() => new Promise((r) => { responder = r; }));
    await montar();
    expect(SipClient).toHaveBeenCalled();
    await waitFor(() => expect(edgeInvoke).toHaveBeenCalledWith('telefonia-turn-creds', expect.objectContaining({ body: {} })));
    // Solta a busca: senão o teto de 1,5 s deste teste dispara o track no meio de outro.
    await act(async () => { responder(okEdge(12)); });
  });

  it('edge ok: a lista TURN chega ao SipClient ANTES do makeCall', async () => {
    edgeInvoke.mockImplementation(async () => okEdge(12));
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(sipClientMock.makeCall).toHaveBeenCalledTimes(1);
    const ordemDefinir = sipClientMock.definirIceServers.mock.invocationCallOrder.at(-1) ?? Infinity;
    expect(sipClientMock.definirIceServers).toHaveBeenLastCalledWith(TURN);
    expect(ordemDefinir).toBeLessThan(sipClientMock.makeCall.mock.invocationCallOrder[0]);
    expect(turnIndisponivel()).toHaveLength(0);
  });

  it('edge dormente (503): a ligação segue com STUN e turn_indisponivel sai UMA vez por página', async () => {
    const { result } = await montar();
    await waitFor(() => expect(turnIndisponivel()).toHaveLength(1));
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(sipClientMock.makeCall).toHaveBeenCalledTimes(1);
    expect(sipClientMock.definirIceServers).toHaveBeenLastCalledWith(null);
    expect(edgeInvoke.mock.calls.length).toBeGreaterThanOrEqual(2);
    expect(turnIndisponivel()).toEqual([['telefonia.turn_indisponivel', { codigo: 'turn_nao_configurado' }]]);
  });

  it('credencial com menos de 3 h de vida não serve para ligar: o SipClient recebe null', async () => {
    edgeInvoke.mockImplementation(async () => okEdge(2));
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(sipClientMock.makeCall).toHaveBeenCalledTimes(1);
    expect(sipClientMock.definirIceServers).toHaveBeenLastCalledWith(null);
  });

  it('edge pendurada: a ligação não espera além do teto e sai com STUN', async () => {
    edgeInvoke.mockImplementation(() => new Promise(() => { /* nunca responde */ }));
    const { result } = await montar();
    const t0 = Date.now();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(sipClientMock.makeCall).toHaveBeenCalledTimes(1);
    expect(Date.now() - t0).toBeLessThan(3000);
    expect(sipClientMock.definirIceServers).toHaveBeenLastCalledWith(null);
    expect(turnIndisponivel()).toEqual([['telefonia.turn_indisponivel', { codigo: 'timeout' }]]);
  }, 10_000);

  it('atender: a lista TURN chega ao SipClient antes do acceptIncoming', async () => {
    edgeInvoke.mockImplementation(async () => okEdge(12));
    const { result } = await montar();
    await act(async () => { await handler('incomingCall')({ phone: '37977776666', displayName: null, sipCallId: 'sip-in' } as IncomingCallInfo); });
    await waitFor(() => expect(result.current.incomingCall?.sipCallId).toBe('sip-in'));
    await act(async () => { await result.current.acceptIncoming(); });
    expect(sipClientMock.acceptIncoming).toHaveBeenCalledTimes(1);
    const ordemDefinir = sipClientMock.definirIceServers.mock.invocationCallOrder.at(-1) ?? Infinity;
    expect(sipClientMock.definirIceServers).toHaveBeenLastCalledWith(TURN);
    expect(ordemDefinir).toBeLessThan(sipClientMock.acceptIncoming.mock.invocationCallOrder[0]);
  });

  it('iceFalhou do SipClient vira telefonia.ice_falhou com direção e se havia TURN', async () => {
    await montar();
    await act(async () => { handler('iceFalhou')({ direcao: 'saida', turn: true }); });
    expect(trackMock).toHaveBeenCalledWith('telefonia.ice_falhou', { direcao: 'saida', turn: true });
  });
});
