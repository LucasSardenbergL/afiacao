// Fase 5 (E3): teclado da ligação — DTMF guardado pela lente na fonte. Mocks no molde do robustez.
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';
import type { ReactNode } from 'react';

const { sipClientMock, invokeMock, trackMock, autoGrava, transcricao } = vi.hoisted(() => ({
  sipClientMock: {
    connect: vi.fn(), disconnect: vi.fn(), makeCall: vi.fn(), hangUp: vi.fn(),
    on: vi.fn(), off: vi.fn(), getState: vi.fn(() => 'idle'),
    getCallDurationSeconds: vi.fn(() => 30), getConversa: vi.fn(() => ({ aceita: true, inicioMs: 1_000_000, fimMs: 1030000, duracaoSegundos: 30 })), fecharRelogio: vi.fn(), getUltimaFalha: vi.fn(() => null), mute: vi.fn(), unmute: vi.fn(),
    isMuted: vi.fn(() => false), acceptIncoming: vi.fn(), rejectIncoming: vi.fn(),
    isRegistered: vi.fn(() => true), reservarSlot: vi.fn(), reconectar: vi.fn(), enviarDtmf: vi.fn(() => true),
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
import { logCallStart } from '@/lib/call-log/record';
import { toast } from 'sonner';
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
  micTrack = { enabled: true, stop: vi.fn() };
  const fakeMic = { getTracks: () => [micTrack] } as unknown as MediaStream;
  Object.defineProperty(navigator, 'mediaDevices', { configurable: true, value: { getUserMedia: vi.fn(async () => fakeMic) } });
  playSpy = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined);
});

afterEach(() => {
  setLensActive(false);
  playSpy.mockRestore();
});

describe('E3 — enviarDtmf', () => {
  it('chega ao SipClient e devolve o que ele devolveu', async () => {
    const { result } = await montar();
    let ok = false;
    act(() => { ok = result.current.enviarDtmf('2'); });
    expect(ok).toBe(true);
    expect(sipClientMock.enviarDtmf).toHaveBeenCalledWith('2');
  });

  it('na lente NÃO chega ao SipClient (WebRTC fura o write-guard: guarda na fonte)', async () => {
    const { result } = await montar();
    setLensActive(true);
    let ok = true;
    act(() => { ok = result.current.enviarDtmf('2'); });
    expect(ok).toBe(false);
    expect(sipClientMock.enviarDtmf).not.toHaveBeenCalled();
    expect(toast.error).toHaveBeenCalledWith('Teclado da ligação indisponível na lente (somente leitura).');
  });
});
