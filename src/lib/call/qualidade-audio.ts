// src/lib/call/qualidade-audio.ts
//
// Resumo da qualidade do áudio (Fase 6, G2 — plano 2026-12-13-telefonia-fase-6-qualidade).
// Puro: recebe o RTCStatsReport (Map-like) e devolve o formato da coluna `call_log.qualidade_audio`.
// - envio: o que SAIU daqui (outbound-rtp) e o que o OUTRO lado diz ter recebido (remote-inbound-rtp);
// - recebimento: o que CHEGOU aqui (inbound-rtp).
// AUSENTE ≠ ZERO: campo que o navegador não reportou é `null`. Zero medido (0 bytes recebidos)
// continua 0 — é justamente o sinal de áudio de um lado só.
// v2 (Fase 7, plano 2026-12-13-telefonia-fase-7-infra): `rota` = tipo dos candidatos do par ICE
// selecionado. É o sensor do TURN: `local='relay'` = a mídia passou pelo relay. Sem par → null.

type TipoCandidato = 'host' | 'srflx' | 'prflx' | 'relay';
interface RotaMidia {
  local: TipoCandidato | null;
  remoto: TipoCandidato | null;
  /** Transporte do candidato local até o servidor do outro lado (ou até o relay). */
  protocolo: 'udp' | 'tcp' | null;
  /** Só quando local='relay': como o navegador fala com o TURN (o caso de UDP bloqueado é tcp/tls). */
  relayProtocolo: 'udp' | 'tcp' | 'tls' | null;
}

export interface ResumoQualidade {
  v: 2;
  envio: { bytes: number | null; pacotes: number | null; perdidosRemoto: number | null; jitterRemotoMs: number | null };
  recebimento: { bytes: number | null; pacotes: number | null; perdidos: number | null; jitterMs: number | null };
  rttMs: number | null;
  rota: RotaMidia | null;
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

const TIPOS: readonly TipoCandidato[] = ['host', 'srflx', 'prflx', 'relay'];
function doVocabulario<T extends string>(v: unknown, vocab: readonly T[]): T | null {
  return typeof v === 'string' && (vocab as readonly string[]).includes(v) ? (v as T) : null;
}

/** Par selecionado: o que o `transport` aponta; sem ele, o `nominated` que deu certo. */
function lerRota(porId: Map<string, Stat>, pares: Stat[], transportes: Stat[]): RotaMidia | null {
  let par: Stat | undefined;
  for (const t of transportes) {
    const id = t.selectedCandidatePairId;
    if (typeof id === 'string' && porId.has(id)) { par = porId.get(id); break; }
  }
  par ??= pares.find((p) => p.nominated === true && p.state === 'succeeded');
  if (!par) return null;
  const local = porId.get(String(par.localCandidateId)) ?? {};
  const remoto = porId.get(String(par.remoteCandidateId)) ?? {};
  return {
    local: doVocabulario(local.candidateType, TIPOS),
    remoto: doVocabulario(remoto.candidateType, TIPOS),
    protocolo: doVocabulario(local.protocol, ['udp', 'tcp'] as const),
    relayProtocolo: doVocabulario(local.relayProtocol, ['udp', 'tcp', 'tls'] as const),
  };
}

export function resumirStats(relatorio: RelatorioStats): ResumoQualidade | null {
  let saida: Stat | null = null;
  let entrada: Stat | null = null;
  let remota: Stat | null = null;
  const porId = new Map<string, Stat>();
  const pares: Stat[] = [];
  const transportes: Stat[] = [];
  relatorio.forEach((s) => {
    if (typeof s.id === 'string') porId.set(s.id, s);
    if (s.type === 'candidate-pair') pares.push(s);
    if (s.type === 'transport') transportes.push(s);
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
    v: 2,
    envio: { bytes: num(o.bytesSent), pacotes: num(o.packetsSent), perdidosRemoto: num(r.packetsLost), jitterRemotoMs: ms(r.jitter) },
    recebimento: { bytes: num(i.bytesReceived), pacotes: num(i.packetsReceived), perdidos: num(i.packetsLost), jitterMs: ms(i.jitter) },
    rttMs: ms(r.roundTripTime),
    rota: lerRota(porId, pares, transportes),
  };
}
