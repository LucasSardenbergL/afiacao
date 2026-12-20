// src/lib/call-log/kpis.ts
//
// KPIs da Central de Telefonia (Fase 6, G5 — plano 2026-12-13-telefonia-fase-6-qualidade).
// Puro: recebe as linhas da janela e devolve números. AUSENTE ≠ ZERO: sem denominador o número é
// `null` e a tela escreve "sem dado". Zero só quando houve ligação e nenhuma caiu no recorte.
import type { CallLogRow } from '@/types/call-log';

export type LinhaKpi = Pick<CallLogRow, 'direction' | 'status' | 'duration_seconds' | 'started_at'> & {
  resultado_comercial?: string | null;
};

export interface KpisTelefonia {
  /** Linhas lidas na janela (inclui as ainda em curso e as que falharam). */
  total: number;
  /** status 'ended': feita ≥3s ou recebida atendida (régua da Fase 4.2, `desfecho.ts`). */
  atendidas: number | null;
  /** Recebida que tocou e ninguém atendeu. */
  perdidas: number | null;
  /** Feita sem conversa: não atendida (inclui caixa postal <3s), ocupado, recusada, cancelada. */
  naoAtendidas: number | null;
  /** Média de duração das atendidas COM duração > 0 (0 é o default da coluna = ausência). */
  duracaoMediaSeg: number | null;
  /** Elegíveis com resultado comercial / elegíveis (0..1). */
  taxaResultado: number | null;
}

const NAO_ATENDIDA_FEITA = new Set(['missed', 'busy', 'rejected', 'canceled']);
/** Os mesmos desfechos que mostram o card de resultado na 5.4 (encerrada ≠ failed). */
const ENCERRADA_COM_CARD = new Set(['ended', 'missed', 'busy', 'rejected', 'canceled']);

function elegivelResultado(r: LinhaKpi, inicioMs: number): boolean {
  if (!ENCERRADA_COM_CARD.has(r.status)) return false;
  // A recebida perdida não abre o card: não há o que marcar.
  if (r.direction === 'inbound' && r.status === 'missed') return false;
  // Antes da publicação da 5.4 não havia onde marcar: contar deflacionaria a taxa.
  const t = Date.parse(r.started_at);
  return Number.isFinite(t) && t >= inicioMs;
}

export function calcularKpis(
  linhas: readonly LinhaKpi[],
  opts: { inicioResultado: string },
): KpisTelefonia {
  const total = linhas.length;
  if (total === 0) {
    return { total: 0, atendidas: null, perdidas: null, naoAtendidas: null, duracaoMediaSeg: null, taxaResultado: null };
  }
  const inicioMs = Date.parse(opts.inicioResultado);
  let atendidas = 0;
  let perdidas = 0;
  let naoAtendidas = 0;
  let somaDur = 0;
  let nDur = 0;
  let elegiveis = 0;
  let comResultado = 0;

  for (const r of linhas) {
    if (r.status === 'ended') {
      atendidas += 1;
      if (r.duration_seconds > 0) { somaDur += r.duration_seconds; nDur += 1; }
    } else if (r.direction === 'inbound' && r.status === 'missed') {
      perdidas += 1;
    } else if (r.direction === 'outbound' && NAO_ATENDIDA_FEITA.has(r.status)) {
      naoAtendidas += 1;
    }
    if (elegivelResultado(r, inicioMs)) {
      elegiveis += 1;
      if (r.resultado_comercial) comResultado += 1;
    }
  }

  return {
    total,
    atendidas,
    perdidas,
    naoAtendidas,
    duracaoMediaSeg: nDur > 0 ? Math.round(somaDur / nDur) : null,
    taxaResultado: elegiveis > 0 ? comResultado / elegiveis : null,
  };
}
