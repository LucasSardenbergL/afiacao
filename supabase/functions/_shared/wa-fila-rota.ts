// ESPELHO de src/lib/whatsapp/fila-rota.ts — NÃO edite aqui: edite a fonte e copie (whatsapp-nucleo.parity.test.ts).
// Composição PURA da fila da rota (extraída de useRouteContactList, PR-6). A tela /rota/propostas e o
// motor de disparo (edge whatsapp-disparo-rota) montam a fila com ESTE código. A edge usa a cópia
// `supabase/functions/_shared/wa-fila-rota.ts`, idêntica salvo os especificadores de import
// (whatsapp-nucleo.parity.test.ts). Sem I/O: as linhas chegam já lidas.
import { normalizeCityKey, cityKeyEquals } from './wa-route-city.ts';
import type { CityKey } from './wa-route-city.ts';
import type { ContactCandidate, ContactConfig } from './wa-contact-list.ts';
import type { ContatoLog, OutcomeStatus, SinaisContato } from './wa-route-outcome.ts';
import { spBusinessDate } from './wa-sp-day.ts';

/** Margem média da empresa (v1 — spec §6.5 q2; calibrar no piloto/codex). */
export const MARGEM_MEDIA_V1 = 0.22;

export interface VisitScoreRow {
  customer_user_id: string;
  farmer_id: string | null;
  city: string | null;
  visit_score: number | null;
}
export interface MetricRow {
  customer_user_id: string | null;
  ticket_medio_90d: number | null;
  intervalo_medio_dias: number | null;
  dias_desde_ultima_compra: number | null;
  is_cold_start: boolean | null;
}
export interface RouteConfigRow {
  win_back_reserva_pct: number;
  cold_start_piso_dia: number;
  capacidade_ligacoes_dia: number;
  cadencia_min_dias: number;
}
export type ContactLogRow = { customer_user_id: string | null; status: string | null; created_at: string; data_rota: string };

const OUTCOMES = ['convertido', 'respondido', 'sem_resposta', 'opt_out'] as const satisfies readonly OutcomeStatus[];
const ehOutcome = (v: string | null): v is OutcomeStatus => OUTCOMES.some((o) => o === v);

/**
 * Candidatos das cidades-alvo: o filtro do servidor (city_norm) é um SUPERSET seguro, e quem julga a UF
 * é o cityKeyEquals (cadastro sem UF casa por cidade). Dedupe por cliente: páginas paralelas podem trazer
 * uma linha repetida, e cliente 2× na fila ocuparia 2 slots.
 */
export function filtrarCandidatosPorCidade(scores: VisitScoreRow[], cidades: CityKey[]): VisitScoreRow[] {
  const porCliente = new Map<string, VisitScoreRow>();
  for (const r of scores) {
    const ck = normalizeCityKey(r.city);
    if (ck === null || !cidades.some(pc => cityKeyEquals(pc, ck))) continue;
    if (!porCliente.has(r.customer_user_id)) porCliente.set(r.customer_user_id, r);
  }
  return [...porCliente.values()];
}

/**
 * Linhas de route_contact_log → ContatoLog por cliente. Só os 4 desfechos que a cadência lê entram (NULL e
 * status legados ficam fora). Dedupe por (cliente|created_at|status): o opt_out recente aparece nas 2
 * leituras (full-history e janela 90d).
 */
export function logsDeContatoPorCliente(rows: ContactLogRow[]): Map<string, ContatoLog[]> {
  const seen = new Set<string>();
  const byCustomer = new Map<string, ContatoLog[]>();
  for (const r of rows) {
    if (r.customer_user_id === null || !ehOutcome(r.status)) continue;
    const k = `${r.customer_user_id}|${r.created_at}|${r.status}`;
    if (seen.has(k)) continue;
    seen.add(k);
    const log: ContatoLog = { status: r.status, dataNegocio: spBusinessDate(r.created_at), dataRota: r.data_rota };
    const arr = byCustomer.get(r.customer_user_id);
    if (arr) arr.push(log); else byCustomer.set(r.customer_user_id, [log]);
  }
  return byCustomer;
}

/** Config da lista com os defaults históricos da tela (linha ausente = defaults, não zero). */
export function configDaLista(cfgRow: RouteConfigRow | null): ContactConfig {
  return {
    winBackReservaPct: cfgRow?.win_back_reserva_pct ?? 0.2,
    coldStartPisoDia: cfgRow?.cold_start_piso_dia ?? 3,
    capacidadeLigacoes: cfgRow?.capacidade_ligacoes_dia ?? 40,
    cadenciaMinDias: cfgRow?.cadencia_min_dias ?? 3,
  };
}

/** Linha de score + métrica + sinais → ContactCandidate (a entrada do buildContactList). */
export function montarCandidatosRota(
  cands: VisitScoreRow[],
  metricas: MetricRow[],
  sinaisPorCliente: Map<string, SinaisContato>,
): ContactCandidate[] {
  const mByUser = new Map(metricas.map(m => [m.customer_user_id, m]));
  return cands.map(r => {
    const m = mByUser.get(r.customer_user_id);
    const ck = normalizeCityKey(r.city) ?? { city: '', uf: '' };
    const sinais = sinaisPorCliente.get(r.customer_user_id);
    return {
      customerUserId: r.customer_user_id,
      farmerId: r.farmer_id,
      cityKey: ck,
      pConverte: Math.max(0, Math.min(1, (r.visit_score ?? 0) / 100)),
      ticketEsperado: m?.ticket_medio_90d ?? 0,
      margemPerc: MARGEM_MEDIA_V1,
      diasDesdeUltima: m?.dias_desde_ultima_compra ?? null,
      intervaloMedioDias: m?.intervalo_medio_dias ?? null,
      isColdStart: m?.is_cold_start ?? false,
      optOut: sinais?.optOut ?? false,
      contatadoHaDias: sinais?.contatadoHaDiasParaGate ?? null,
      fechouHoje: sinais?.jaConvertidoNaRota ?? false,
      janela24hAberta: false,   // WhatsApp 24h — fora do escopo do closed-loop de ligação
      margemNegativaConhecida: false,
    };
  });
}
