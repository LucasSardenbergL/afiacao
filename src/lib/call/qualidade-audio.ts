// src/lib/call/qualidade-audio.ts
//
// Resumo da qualidade do áudio (Fase 6, G2 — plano 2026-12-13-telefonia-fase-6-qualidade).
// Puro: recebe o RTCStatsReport (Map-like) e devolve o formato da coluna `call_log.qualidade_audio`.
// - envio: o que SAIU daqui (outbound-rtp) e o que o OUTRO lado diz ter recebido (remote-inbound-rtp);
// - recebimento: o que CHEGOU aqui (inbound-rtp).
// AUSENTE ≠ ZERO: campo que o navegador não reportou é `null`. Zero medido (0 bytes recebidos)
// continua 0 — é justamente o sinal de áudio de um lado só.

export interface ResumoQualidade {
  v: 1;
  envio: { bytes: number | null; pacotes: number | null; perdidosRemoto: number | null; jitterRemotoMs: number | null };
  recebimento: { bytes: number | null; pacotes: number | null; perdidos: number | null; jitterMs: number | null };
  rttMs: number | null;
}

type Stat = Record<string, unknown>;
interface RelatorioStats { forEach(cb: (s: Stat) => void): void }

function num(v: unknown): number | null {
  return typeof v === 'number' && Number.isFinite(v) ? v : null;
}
function ms(segundos: unknown): number | null {
  const s = num(segundos);
  return s === null ? null : Math.round(s * 1000);
}
function ehAudio(s: Stat): boolean {
  return (s.kind ?? s.mediaType) === 'audio';
}

export function resumirStats(relatorio: RelatorioStats): ResumoQualidade | null {
  let saida: Stat | null = null;
  let entrada: Stat | null = null;
  let remota: Stat | null = null;
  relatorio.forEach((s) => {
    if (!ehAudio(s)) return;
    if (s.type === 'outbound-rtp' && !saida) saida = s;
    else if (s.type === 'inbound-rtp' && !entrada) entrada = s;
    else if (s.type === 'remote-inbound-rtp' && !remota) remota = s;
  });
  if (!saida && !entrada) return null;
  const o: Stat = saida ?? {};
  const i: Stat = entrada ?? {};
  const r: Stat = remota ?? {};
  return {
    v: 1,
    envio: { bytes: num(o.bytesSent), pacotes: num(o.packetsSent), perdidosRemoto: num(r.packetsLost), jitterRemotoMs: ms(r.jitter) },
    recebimento: { bytes: num(i.bytesReceived), pacotes: num(i.packetsReceived), perdidos: num(i.packetsLost), jitterMs: ms(i.jitter) },
    rttMs: ms(r.roundTripTime),
  };
}
