/**
 * Plano 2026-12-12-telefonia-fase-4-robustez, PR 4.1, no contexto:
 * - C1  o áudio remoto toca no PROVIDER (sem discador montado)
 * - C3  cliente desiste no toque → o modal some; desistência no meio do "Atender" não atende nada
 * - C4  trava única saída × entrante
 * - C5  registro do ramal não vira estado de LIGAÇÃO; ramal tem estado próprio (E5)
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

async function tocar(result: { current: ReturnType<typeof useWebRTCCallContext> }, sipCallId = 'sip-in') {
  await act(async () => {
    await handler('incomingCall')({ phone: '37977776666', displayName: null, sipCallId } as IncomingCallInfo);
  });
  await waitFor(() => expect(result.current.incomingCall?.sipCallId).toBe(sipCallId));
}

describe('C3 — entrante que desiste no toque', () => {
  it('incomingClosed não atendida da MESMA entrante → modal some e avisa "Chamada perdida"', async () => {
    const { result } = await montar();
    await tocar(result);
    await act(async () => { await handler('incomingClosed')({ sipCallId: 'sip-in', answered: false, durationSeconds: 0 }); });
    expect(result.current.incomingCall).toBeNull();
    expect(toast.info).toHaveBeenCalledWith('Chamada perdida', expect.anything());
  });

  it('controle: incomingClosed de OUTRA sessão não mexe na entrante da tela', async () => {
    const { result } = await montar();
    await tocar(result);
    await act(async () => { await handler('incomingClosed')({ sipCallId: 'sip-velha', answered: false, durationSeconds: 0 }); });
    expect(result.current.incomingCall?.sipCallId).toBe('sip-in');
  });

  it('cliente desiste enquanto o "Atender" abre o microfone → nada é atendido', async () => {
    const { result } = await montar();
    await tocar(result);
    const fakeMic = { getTracks: () => [micTrack] } as unknown as MediaStream;
    (navigator.mediaDevices.getUserMedia as ReturnType<typeof vi.fn>).mockImplementationOnce(async () => {
      await handler('incomingClosed')({ sipCallId: 'sip-in', answered: false, durationSeconds: 0 });
      return fakeMic;
    });
    await act(async () => { await result.current.acceptIncoming(); });
    expect(sipClientMock.acceptIncoming).not.toHaveBeenCalled();
    expect(micTrack.stop).toHaveBeenCalled(); // microfone liberado
    expect(result.current.callDirection).toBeNull();
  });

  it('controle: atender passa o sipCallId da tela ao SipClient', async () => {
    const { result } = await montar();
    await tocar(result);
    await act(async () => { await result.current.acceptIncoming(); });
    expect(sipClientMock.acceptIncoming).toHaveBeenCalledWith(expect.anything(), 'sip-in');
  });
});

describe('C4 — trava única saída × entrante', () => {
  it('entrante tocando → "Ligar" é recusado (sem call_log, sem INVITE)', async () => {
    const { result } = await montar();
    await tocar(result);
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(sipClientMock.makeCall).not.toHaveBeenCalled();
    expect(logCallStart).not.toHaveBeenCalledWith(expect.objectContaining({ direction: 'outbound' }));
    expect(toast.error).toHaveBeenCalledWith('Atenda ou recuse a chamada recebida antes de ligar.');
  });

  it('a saída reserva o slot no SipClient durante a preparação e libera no fim', async () => {
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(sipClientMock.makeCall).toHaveBeenCalledTimes(1);
    expect(sipClientMock.reservarSlot.mock.calls).toEqual([[true], [false]]);
  });

  it('"Atender" durante a preparação de uma saída é recusado', async () => {
    const { result } = await montar();
    let liberarMic: (m: MediaStream) => void = () => {};
    (navigator.mediaDevices.getUserMedia as ReturnType<typeof vi.fn>).mockImplementationOnce(
      () => new Promise<MediaStream>((r) => { liberarMic = r; }),
    );
    let saida: Promise<boolean> = Promise.resolve(false);
    act(() => { saida = result.current.makeCall('37999998888'); });
    await waitFor(() => expect(navigator.mediaDevices.getUserMedia).toHaveBeenCalled());
    await tocar(result);
    await act(async () => { await result.current.acceptIncoming(); });
    expect(sipClientMock.acceptIncoming).not.toHaveBeenCalled();
    expect(toast.error).toHaveBeenCalledWith('Aguarde: já há uma ligação sendo iniciada.');
    await act(async () => { liberarMic({ getTracks: () => [micTrack] } as unknown as MediaStream); await saida; });
  });
});

describe('C5/E5 — ramal separado do estado da ligação', () => {
  it('registering e register_failed NÃO viram estado de ligação (antes: "Conectando…" e "Erro")', async () => {
    const { result } = await montar();
    act(() => { handler('stateChange')('registering'); });
    expect(result.current.callState).toBe('idle');
    act(() => { handler('stateChange')('register_failed'); });
    expect(result.current.callState).toBe('idle');
  });

  it('evento ramal do SipClient vira ctx.ramal', async () => {
    const { result } = await montar();
    act(() => { handler('ramal')({ status: 'offline', proximaTentativaEm: 123, causa: 'x' }); });
    expect(result.current.ramal).toEqual({ status: 'offline', proximaTentativaEm: 123 });
    act(() => { handler('ramal')({ status: 'online', proximaTentativaEm: null, causa: null }); });
    expect(result.current.ramal.status).toBe('online');
  });

  it('edge recusa as credenciais → ramal sem_ramal (e a ligação mantém o erro documentado)', async () => {
    invokeMock.mockRejectedValueOnce(new Error('Sem ramal: peça ao master para cadastrar'));
    const { result } = renderHook(() => useWebRTCCallContext(), { wrapper });
    await waitFor(() => expect(result.current.ramal.status).toBe('sem_ramal'));
    expect(result.current.callState).toBe('error');
  });

  it('reconectarRamal chega ao SipClient; na lente, não', async () => {
    const { result } = await montar();
    act(() => { result.current.reconectarRamal(); });
    expect(sipClientMock.reconectar).toHaveBeenCalledTimes(1);
    setLensActive(true);
    act(() => { result.current.reconectarRamal(); });
    expect(sipClientMock.reconectar).toHaveBeenCalledTimes(1);
  });
});

describe('C1 — áudio remoto global', () => {
  it('o Provider toca o remoteStream sem nenhum discador montado', async () => {
    await montar();
    const audio = document.querySelector('[data-testid="audio-remoto-global"]') as HTMLAudioElement | null;
    expect(audio).not.toBeNull();
    const remoto = { id: 'remoto' } as unknown as MediaStream;
    act(() => { handler('remoteStream')(remoto); });
    expect(audio!.srcObject).toBe(remoto);
    expect(playSpy).toHaveBeenCalled();
  });
});
