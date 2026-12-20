/**
 * Plano 2026-12-11-telefonia-central-melhorias, Tarefas 1.2 e 1.3.
 * - 1.2: `forceRecord: false` explícito DESLIGA a gravação mesmo para cliente conhecido
 *   (antes `false || shouldAutoRecord` reacendia). Ausente → regra automática.
 * - 1.3: ramal desconectado ou microfone negado NÃO gravam call_log (antes a linha nascia e
 *   ficava presa em 'ringing'); INVITE que lança depois do insert fecha a linha como 'failed'.
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';
import type { ReactNode } from 'react';

const { sipClientMock, invokeMock, trackMock, autoGrava } = vi.hoisted(() => ({
  sipClientMock: {
    connect: vi.fn(), disconnect: vi.fn(), makeCall: vi.fn(), hangUp: vi.fn(),
    on: vi.fn(), off: vi.fn(), getState: vi.fn(() => 'idle'),
    getCallDurationSeconds: vi.fn(() => 0), getQualidade: vi.fn(() => null), getConversa: vi.fn(() => ({ aceita: false, inicioMs: null, fimMs: null, duracaoSegundos: null })), fecharRelogio: vi.fn(), getUltimaFalha: vi.fn(() => null), mute: vi.fn(), unmute: vi.fn(),
    isMuted: vi.fn(() => false), acceptIncoming: vi.fn(), isRegistered: vi.fn(() => true), reservarSlot: vi.fn(), definirIceServers: vi.fn(), reconectar: vi.fn(),
  },
  invokeMock: vi.fn(),
  trackMock: vi.fn(),
  autoGrava: { valor: true },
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
    kind: 'cliente' as const, customerUserId: 'cust-1', matchConfidence: 'last8' as const,
    phoneNormalized: raw.replace(/\D/g, ''),
  })),
  shouldAutoRecord: () => autoGrava.valor,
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
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    auth: { getUser: vi.fn(async () => ({ data: { user: { id: 'vendedora-1' } } })) },
    from: vi.fn(() => { throw new Error('from inesperado'); }),
    functions: { invoke: vi.fn(async () => ({ data: null, error: null })) },
  },
}));

import { toast } from 'sonner';
import { WebRTCCallProvider } from '../WebRTCCallContext';
import { useWebRTCCallContext } from '../webrtc-call-context';
import { SipClient } from '@/lib/sip/sip-client';
import { logCallStart, logClosed } from '@/lib/call-log/record';
import { mixPrerollWithMic } from '@/lib/sip/audio-preroll';

const wrapper = ({ children }: { children: ReactNode }) => <WebRTCCallProvider>{children}</WebRTCCallProvider>;
const fakeCreds = { wsUri: 'wss://x', sipDomain: 'd', username: 'u', password: 'p' };
const fakeMic = { getTracks: () => [{ stop: vi.fn() }] } as unknown as MediaStream;

function micQue(impl: () => Promise<MediaStream>) {
  Object.defineProperty(navigator, 'mediaDevices', { configurable: true, value: { getUserMedia: vi.fn(impl) } });
}

async function montar() {
  const r = renderHook(() => useWebRTCCallContext(), { wrapper });
  await waitFor(() => expect(SipClient).toHaveBeenCalled());
  return r;
}

beforeEach(() => {
  vi.clearAllMocks();
  invokeMock.mockResolvedValue(fakeCreds);
  sipClientMock.isRegistered.mockReturnValue(true);
  sipClientMock.makeCall.mockImplementation(() => {});
  autoGrava.valor = true;
  micQue(async () => fakeMic);
});

describe('1.2 — gravação obedece ao switch', () => {
  // A decisão de gravar se vê na MIXAGEM do aviso LGPD (desde a Fase 2, `recorded` do insert nasce
  // sempre false e só vira true no fim, com conteúdo transcrito).
  it('forceRecord:false com cliente conhecido → sem aviso/transcrição', async () => {
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888', { forceRecord: false }); });
    expect(sipClientMock.makeCall).toHaveBeenCalled();
    expect(mixPrerollWithMic).not.toHaveBeenCalled();
    expect(trackMock).toHaveBeenCalledWith('telefonia.ligacao_gravacao_desligada', expect.objectContaining({ direcao: 'outbound' }));
  });

  it('controle: sem opts, cliente conhecido segue a regra automática → com aviso', async () => {
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(mixPrerollWithMic).toHaveBeenCalledTimes(1);
  });

  it('forceRecord:true com número que a regra não grava → com aviso', async () => {
    autoGrava.valor = false;
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888', { forceRecord: true }); });
    expect(mixPrerollWithMic).toHaveBeenCalledTimes(1);
  });

  it('insert do call_log nasce recorded:false (só vira true com conteúdo, no fim)', async () => {
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(logCallStart).toHaveBeenCalledWith(expect.objectContaining({ recorded: false }));
  });
});

describe('1.3 — nada preso em "tocando"', () => {
  it('ramal desconectado → sem call_log, sem INVITE, toast pt-BR e funil', async () => {
    sipClientMock.isRegistered.mockReturnValue(false);
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(logCallStart).not.toHaveBeenCalled();
    expect(sipClientMock.makeCall).not.toHaveBeenCalled();
    expect(toast.error).toHaveBeenCalledWith('Ramal desconectado. Aguarde reconectar ou recarregue a página.');
    expect(trackMock).toHaveBeenCalledWith('telefonia.ligacao_registro_ausente', expect.objectContaining({ direcao: 'outbound' }));
  });

  it('microfone negado → sem call_log, sem INVITE, toast pt-BR', async () => {
    micQue(async () => { throw Object.assign(new Error('denied'), { name: 'NotAllowedError' }); });
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(logCallStart).not.toHaveBeenCalled();
    expect(sipClientMock.makeCall).not.toHaveBeenCalled();
    expect(toast.error).toHaveBeenCalledWith('Permita o microfone para ligar.');
    expect(trackMock).toHaveBeenCalledWith('telefonia.ligacao_mic_negado', expect.anything());
  });

  it('INVITE lança depois do insert → linha fechada como failed', async () => {
    sipClientMock.makeCall.mockImplementation(() => { throw new Error('Not registered'); });
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(logCallStart).toHaveBeenCalledTimes(1);
    const sid = vi.mocked(logCallStart).mock.calls[0][0].sipCallId;
    expect(logClosed).toHaveBeenCalledWith(sid, { status: 'failed', durationSeconds: 0 });
    expect(trackMock).toHaveBeenCalledWith('telefonia.ligacao_falhou', expect.objectContaining({ causa: 'invite' }));
  });

  it('controle: caminho feliz registra tentativa e disca', async () => {
    const { result } = await montar();
    await act(async () => { await result.current.makeCall('37999998888'); });
    expect(sipClientMock.makeCall).toHaveBeenCalledTimes(1);
    expect(logClosed).not.toHaveBeenCalled();
    expect(trackMock).toHaveBeenCalledWith('telefonia.ligacao_tentativa', expect.objectContaining({ direcao: 'outbound' }));
  });
});
