import { describe, it, expect } from 'vitest';
import { resumirStats } from './qualidade-audio';

/** RTCStatsReport é Map-like: o teste usa um Map de verdade. */
function relatorio(...stats: Record<string, unknown>[]) {
  return new Map(stats.map((s, i) => [String(i), s]));
}

const saida = { type: 'outbound-rtp', kind: 'audio', bytesSent: 48000, packetsSent: 600 };
const entrada = { type: 'inbound-rtp', kind: 'audio', bytesReceived: 46000, packetsReceived: 590, packetsLost: 4, jitter: 0.012 };
const remota = { type: 'remote-inbound-rtp', kind: 'audio', packetsLost: 2, jitter: 0.02, roundTripTime: 0.085 };

describe('resumirStats', () => {
  it('lê os dois sentidos e converte jitter/rtt de segundos para ms', () => {
    expect(resumirStats(relatorio(saida, entrada, remota))).toEqual({
      v: 1,
      envio: { bytes: 48000, pacotes: 600, perdidosRemoto: 2, jitterRemotoMs: 20 },
      recebimento: { bytes: 46000, pacotes: 590, perdidos: 4, jitterMs: 12 },
      rttMs: 85,
    });
  });

  it('campo ausente vira null, nunca 0 (sem remote-inbound: perda e rtt do outro lado desconhecidos)', () => {
    const r = resumirStats(relatorio(saida, { type: 'inbound-rtp', kind: 'audio', bytesReceived: 10 }));
    expect(r?.envio).toEqual({ bytes: 48000, pacotes: 600, perdidosRemoto: null, jitterRemotoMs: null });
    expect(r?.recebimento).toEqual({ bytes: 10, pacotes: null, perdidos: null, jitterMs: null });
    expect(r?.rttMs).toBeNull();
  });

  it('zero medido continua zero (recebeu 0 bytes = áudio de um lado só)', () => {
    const r = resumirStats(relatorio(saida, { ...entrada, bytesReceived: 0, packetsReceived: 0 }));
    expect(r?.recebimento.bytes).toBe(0);
    expect(r?.recebimento.pacotes).toBe(0);
  });

  it('ignora vídeo e aceita o mediaType antigo', () => {
    const r = resumirStats(relatorio(
      { type: 'outbound-rtp', kind: 'video', bytesSent: 999999 },
      { type: 'outbound-rtp', mediaType: 'audio', bytesSent: 100, packetsSent: 5 },
    ));
    expect(r?.envio.bytes).toBe(100);
  });

  it('sem nenhum RTP de áudio: null (não há o que gravar)', () => {
    expect(resumirStats(relatorio({ type: 'candidate-pair', state: 'succeeded' }))).toBeNull();
  });

  it('valor não numérico é ausência', () => {
    const r = resumirStats(relatorio({ type: 'outbound-rtp', kind: 'audio', bytesSent: 'muito' }));
    expect(r?.envio.bytes).toBeNull();
  });
});
