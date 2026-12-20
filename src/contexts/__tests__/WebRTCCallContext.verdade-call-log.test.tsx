/**
 * Plano 2026-12-12-telefonia-fase-4-robustez, PR 4.2 — a verdade do call_log, no contexto:
 * - A6  ocupado / sem resposta / cancelada viram o status certo (não "Falhou"), aviso em pt-BR
 * - A10 atendida = accept E duração mínima (caixa postal curta = não atendida)
 * - A5  o fim da entrante espera o insert do toque (nunca fica 'ringing' para sempre)
 * - A8  farmer_calls usa a MESMA âncora do call_log (o accept), não o makeCall
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';
import type { ConversaSip } from '@/lib/sip/types';
import type { DesfechoFalha } from '@/lib/call-log/desfecho';
import type { QualidadeAmostrada } from '@/lib/sip/sip-client';
import type { ReactNode } from 'react';

const { sipClientMock, invokeMock, trackMock, autoGrava, transcricao, farmerCallsInserts } = vi.hoisted(() => ({
  farmerCallsInserts: [] as Array<Record<string, unknown>>,
  sipClientMock: {
    connect: vi.fn(), disconnect: vi.fn(), makeCall: vi.fn(), hangUp: vi.fn(),
    on: vi.fn(), off: vi.fn(), getState: vi.fn(() => 'idle'),
    getCallDurationSeconds: vi.fn(() => 30), getQualidade: vi.fn((): QualidadeAmostrada | null => null), getConversa: vi.fn((): ConversaSip => ({ aceita: true, inicioMs: 1_000_000, fimMs: 1030000, duracaoSegundos: 30 })), fecharRelogio: vi.fn(), getUltimaFalha: vi.fn((): DesfechoFalha | null => null), mute: vi.fn(), unmute: vi.fn(),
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
      insert: (payload: Record<string, unknown>) => {
        farmerCallsInserts.push(payload);
        return { select: () => ({ single: async () => ({ data: { id: 'call-1' }, error: null }) }) };
      },
    })),
    functions: { invoke: vi.fn(async () => ({ data: null, error: null })) },
  },
}));

import { WebRTCCallProvider } from '../WebRTCCallContext';
import { useWebRTCCallContext } from '../webrtc-call-context';
import { SipClient } from '@/lib/sip/sip-client';
import { logCallStart, logClosed, logAnswered, registrarQualidade } from '@/lib/call-log/record';
import { classificarFalha } from '@/lib/call-log/desfecho';
import { toast } from 'sonner';
import type { IncomingCallInfo } from '@/lib/sip/types';

const wrapper = ({ children }: { children: ReactNode }) => <WebRTCCallProvider>{children}</WebRTCCallProvider>;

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

const NAO_ACEITA: ConversaSip = { aceita: false, inicioMs: null, fimMs: null, duracaoSegundos: null };
const aceita = (seg: number): ConversaSip => ({ aceita: true, inicioMs: 1_000_000, fimMs: 1_000_000 + seg * 1000, duracaoSegundos: seg });

let playSpy: ReturnType<typeof vi.spyOn>;

beforeEach(() => {
  vi.clearAllMocks();
  invokeMock.mockResolvedValue({ wsUri: 'wss://x', sipDomain: 'd', username: 'u', password: 'p' });
  autoGrava.valor = false;
  transcricao.turns = [];
  transcricao.opts = [];
  farmerCallsInserts.length = 0;
  sipClientMock.getConversa.mockImplementation(() => NAO_ACEITA);
  sipClientMock.getUltimaFalha.mockImplementation(() => null);
  vi.mocked(logCallStart).mockImplementation(async () => ({ ok: true }));
  const fakeMic = { getTracks: () => [{ enabled: true, stop: vi.fn() }] } as unknown as MediaStream;
  Object.defineProperty(navigator, 'mediaDevices', { configurable: true, value: { getUserMedia: vi.fn(async () => fakeMic) } });
  playSpy = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined);
});

afterEach(() => {
  playSpy.mockRestore();
});

/** Disca e devolve o sipCallId da linha criada. */
async function discar(result: { current: ReturnType<typeof useWebRTCCallContext> }) {
  await act(async () => { await result.current.makeCall('37999998888'); });
  expect(logCallStart).toHaveBeenCalledTimes(1);
  return vi.mocked(logCallStart).mock.calls[0][0].sipCallId as string;
}

async function estado(s: string) {
  await act(async () => { handler('stateChange')(s); });
}

describe('A6 — causa do JsSIP vira o status certo (não "Falhou")', () => {
  it('ocupado → call_log busy, estado público busy, aviso informativo em pt-BR', async () => {
    const { result } = await montar();
    const sid = await discar(result);
    sipClientMock.getUltimaFalha.mockImplementation(() => classificarFalha('Busy'));
    await estado('busy');
    expect(result.current.callState).toBe('busy');
    expect(logClosed).toHaveBeenCalledWith(sid, { status: 'busy', durationSeconds: 0 });
    expect(toast.info).toHaveBeenCalledWith('O número está ocupado.');
  });

  it('sem resposta → call_log missed ("não atendida"), estado público noanswer', async () => {
    const { result } = await montar();
    const sid = await discar(result);
    sipClientMock.getUltimaFalha.mockImplementation(() => classificarFalha('No Answer'));
    await estado('noanswer');
    expect(result.current.callState).toBe('noanswer');
    expect(logClosed).toHaveBeenCalledWith(sid, { status: 'missed', durationSeconds: 0 });
  });

  it('a vendedora desliga antes do accept → canceled (antes virava missed)', async () => {
    const { result } = await montar();
    const sid = await discar(result);
    await act(async () => { await result.current.endCall(); });
    expect(logClosed).toHaveBeenCalledWith(sid, { status: 'canceled', durationSeconds: 0 });
    expect(logClosed).toHaveBeenCalledTimes(1);
  });
});

describe('A10 — atendida exige accept E duração mínima', () => {
  it('caixa postal: aceita e 2s → missed, sem promover a atendida', async () => {
    const { result } = await montar();
    const sid = await discar(result);
    sipClientMock.getConversa.mockImplementation(() => aceita(2));
    await estado('ended');
    expect(logClosed).toHaveBeenCalledWith(sid, { status: 'missed', durationSeconds: 2 });
    expect(logAnswered).not.toHaveBeenCalled();
  });

  it('aceita e 0s (desligou no ato) → missed, não canceled: o accept existiu', async () => {
    const { result } = await montar();
    const sid = await discar(result);
    sipClientMock.getConversa.mockImplementation(() => aceita(0));
    await estado('ended');
    expect(logClosed).toHaveBeenCalledWith(sid, { status: 'missed', durationSeconds: 0 });
  });

  it('controle: aceita e 3s → ended e answered', async () => {
    const { result } = await montar();
    const sid = await discar(result);
    sipClientMock.getConversa.mockImplementation(() => aceita(3));
    await estado('ended');
    expect(logClosed).toHaveBeenCalledWith(sid, { status: 'ended', durationSeconds: 3 });
    expect(logAnswered).toHaveBeenCalledWith(sid);
  });

  it('endCall pela vendedora numa conversa de 40s → ended', async () => {
    const { result } = await montar();
    const sid = await discar(result);
    sipClientMock.getConversa.mockImplementation(() => aceita(40));
    await act(async () => { await result.current.endCall(); });
    expect(logClosed).toHaveBeenCalledWith(sid, { status: 'ended', durationSeconds: 40 });
  });
});

describe('A5 — o fim da entrante espera o insert do toque', () => {
  function insertLento() {
    let soltar: () => void = () => {};
    vi.mocked(logCallStart).mockImplementation(() => new Promise((ok) => { soltar = () => ok({ ok: true }); }));
    return () => soltar();
  }

  it('cliente desiste ANTES do insert terminar → o fechamento só sai depois do insert', async () => {
    const soltar = insertLento();
    await montar();
    let toque!: Promise<unknown>;
    await act(async () => { toque = Promise.resolve(handler('incomingCall')({ phone: '37977776666', displayName: null, sipCallId: 'sip-in' } as IncomingCallInfo)); });
    let fim!: Promise<unknown>;
    await act(async () => { fim = Promise.resolve(handler('incomingClosed')({ sipCallId: 'sip-in', answered: false, durationSeconds: 0 })); });
    expect(logClosed).not.toHaveBeenCalled();
    await act(async () => { soltar(); await toque; await fim; });
    expect(logClosed).toHaveBeenCalledWith('sip-in', { status: 'missed', durationSeconds: 0 });
  });

  it('recusar no 1º toque, antes do insert → rejected só depois do insert', async () => {
    const soltar = insertLento();
    const { result } = await montar();
    let toque!: Promise<unknown>;
    await act(async () => { toque = Promise.resolve(handler('incomingCall')({ phone: '37977776666', displayName: null, sipCallId: 'sip-in' } as IncomingCallInfo)); });
    await waitFor(() => expect(result.current.incomingCall?.sipCallId).toBe('sip-in'));
    act(() => { result.current.rejectIncoming(); });
    await act(async () => { await Promise.resolve(); });
    expect(logClosed).not.toHaveBeenCalled();
    await act(async () => { soltar(); await toque; });
    await waitFor(() => expect(logClosed).toHaveBeenCalledWith('sip-in', { status: 'rejected', durationSeconds: 0 }));
  });

  it('recebida atendida → ended (quem atendeu foi a vendedora: sem regra de caixa postal)', async () => {
    await montar();
    await act(async () => { await handler('incomingCall')({ phone: '37977776666', displayName: null, sipCallId: 'sip-in' } as IncomingCallInfo); });
    await act(async () => { await handler('incomingClosed')({ sipCallId: 'sip-in', answered: true, durationSeconds: 1 }); });
    expect(logClosed).toHaveBeenCalledWith('sip-in', { status: 'ended', durationSeconds: 1 });
  });
});

describe('A8 — uma âncora de duração só (o accept)', () => {
  it('farmer_calls nasce com o início e o fim da conversa do SipClient, igual ao call_log', async () => {
    autoGrava.valor = true;
    const { result, rerender } = await montar();
    const sid = await discar(result);
    await estado('established');
    transcricao.turns = [{ id: 't1', speaker: 'cliente', text: 'pode mandar o orçamento', isFinal: true, startedAt: 1, endedAt: 2 }];
    rerender();
    sipClientMock.getConversa.mockImplementation(() => aceita(42));
    await act(async () => { await result.current.endCall(); });
    await waitFor(() => expect(farmerCallsInserts).toHaveLength(1));
    expect(farmerCallsInserts[0]).toMatchObject({
      started_at: new Date(1_000_000).toISOString(),
      ended_at: new Date(1_042_000).toISOString(),
      duration_seconds: 42,
    });
    expect(logClosed).toHaveBeenCalledWith(sid, { status: 'ended', durationSeconds: 42 });
    expect(sipClientMock.fecharRelogio).toHaveBeenCalled();
  });
});

describe('E6 (Fase 5.4) — o sip_call_id da última ligação sobrevive ao fim', () => {
  it('feita: depois de encerrar, sipCallIdUltima é o sip_call_id da linha (o card grava o resultado nele)', async () => {
    const { result } = await montar();
    expect(result.current.sipCallIdUltima).toBeNull();
    const sid = await discar(result);
    sipClientMock.getConversa.mockImplementation(() => aceita(30));
    await estado('ended');
    expect(result.current.isFinished).toBe(true);
    expect(result.current.sipCallIdUltima).toBe(sid);
  });

  it('recebida atendida: sipCallIdUltima é o sip_call_id da entrante, e segue depois do fim', async () => {
    const { result } = await montar();
    await act(async () => { await handler('incomingCall')({ phone: '37977776666', displayName: null, sipCallId: 'sip-in' } as IncomingCallInfo); });
    await waitFor(() => expect(result.current.incomingCall?.sipCallId).toBe('sip-in'));
    await act(async () => { await result.current.acceptIncoming(); });
    await act(async () => { await handler('incomingClosed')({ sipCallId: 'sip-in', answered: true, durationSeconds: 20 }); });
    await estado('ended');
    expect(result.current.sipCallIdUltima).toBe('sip-in');
  });

  it('recebida NÃO atendida não vira a "última ligação" (não há card de resultado para ela)', async () => {
    const { result } = await montar();
    await act(async () => { await handler('incomingCall')({ phone: '37977776666', displayName: null, sipCallId: 'sip-in' } as IncomingCallInfo); });
    await act(async () => { await handler('incomingClosed')({ sipCallId: 'sip-in', answered: false, durationSeconds: 0 }); });
    expect(result.current.sipCallIdUltima).toBeNull();
  });
});

describe('G2 (Fase 6) — qualidade do áudio gravada no fim da ligação atendida', () => {
  const Q = { v: 2 as const, rota: null, aosSeg: 35, envio: { bytes: 9000, pacotes: 90, perdidosRemoto: 0, jitterRemotoMs: 8 }, recebimento: { bytes: 0, pacotes: 0, perdidos: 0, jitterMs: null }, rttMs: 60 };
  beforeEach(() => {
    sipClientMock.getQualidade.mockImplementation(() => null);
    vi.mocked(registrarQualidade).mockImplementation(async () => ({ ok: true }));
  });

  it('feita atendida (ended): grava a última amostra na linha dela, pela sessão real', async () => {
    const { result } = await montar();
    const sid = await discar(result);
    sipClientMock.getConversa.mockImplementation(() => aceita(40));
    sipClientMock.getQualidade.mockImplementation(() => Q);
    await act(async () => { await result.current.endCall(); });
    await waitFor(() => expect(registrarQualidade).toHaveBeenCalledWith('vendedora-1', sid, Q));
  });

  it('controle: não atendida (caixa postal <3s) não grava qualidade', async () => {
    const { result } = await montar();
    await discar(result);
    sipClientMock.getConversa.mockImplementation(() => aceita(2));
    sipClientMock.getQualidade.mockImplementation(() => Q);
    await act(async () => { await result.current.endCall(); });
    expect(registrarQualidade).not.toHaveBeenCalled();
  });

  it('sem amostra (ligação curta) não grava nada: ausente fica ausente', async () => {
    const { result } = await montar();
    await discar(result);
    sipClientMock.getConversa.mockImplementation(() => aceita(4));
    await act(async () => { await result.current.endCall(); });
    expect(registrarQualidade).not.toHaveBeenCalled();
  });

  it('recebida atendida grava; recebida perdida não', async () => {
    await montar();
    sipClientMock.getQualidade.mockImplementation(() => Q);
    await act(async () => { await handler('incomingCall')({ phone: '37977776666', displayName: null, sipCallId: 'sip-in' } as IncomingCallInfo); });
    await act(async () => { await handler('incomingClosed')({ sipCallId: 'sip-in', answered: true, durationSeconds: 20 }); });
    await act(async () => { await handler('incomingCall')({ phone: '37977775555', displayName: null, sipCallId: 'sip-perdida' } as IncomingCallInfo); });
    await act(async () => { await handler('incomingClosed')({ sipCallId: 'sip-perdida', answered: false, durationSeconds: 0 }); });
    await waitFor(() => expect(registrarQualidade).toHaveBeenCalledWith('vendedora-1', 'sip-in', Q));
    expect(registrarQualidade).toHaveBeenCalledTimes(1);
  });

  it('falha ao gravar: sem toast (é diagnóstico), vai para a telemetria sem PII', async () => {
    vi.mocked(registrarQualidade).mockImplementation(async () => ({ ok: false, etapa: 'qualidade', codigo: '42703' }));
    const { result } = await montar();
    await discar(result);
    sipClientMock.getConversa.mockImplementation(() => aceita(40));
    sipClientMock.getQualidade.mockImplementation(() => Q);
    vi.mocked(toast.error).mockClear();
    await act(async () => { await result.current.endCall(); });
    await waitFor(() => expect(trackMock).toHaveBeenCalledWith('telefonia.qualidade_falhou', { codigo: '42703' }));
    expect(toast.error).not.toHaveBeenCalled();
  });
});
