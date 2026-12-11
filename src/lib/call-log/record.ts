// src/lib/call-log/record.ts
import { supabase } from '@/integrations/supabase/client';
import { buildCallLogInsert, type BuildInsertArgs } from './build-insert';
import type { ResolvedCallParty } from './recording-policy';

// call_log ainda não está nos tipos gerados do Supabase (migration aplicada
// manualmente no Lovable). Casteia o client ANTES do .from() pra o nome da
// tabela não bater na union de tabelas tipada (senão TS2769 no typecheck:strict).
// eslint-disable-next-line @typescript-eslint/no-explicit-any
const tbl = () => (supabase as any).from('call_log');

/**
 * Resultado de cada escrita no call_log. supabase-js NÃO lança em erro do banco (RLS, coluna,
 * enum): devolve `{ error }`. Antes, só o try/catch existia e a falha sumia sem nem console.
 * O caller decide o aviso (`avisarFalhaRegistro`, em aviso-falha.ts).
 */
export type EtapaRegistro = 'inicio' | 'enriquecer' | 'atendida' | 'gravada' | 'fechar' | 'ack';
export type ResultadoRegistro = { ok: true } | { ok: false; etapa: EtapaRegistro; codigo: string };

async function executar(etapa: EtapaRegistro, op: () => PromiseLike<{ error: { code?: string } | null }>): Promise<ResultadoRegistro> {
  try {
    const { error } = await op();
    if (error) {
      console.error(`[call-log] ${etapa}`, error);
      return { ok: false, etapa, codigo: error.code ?? 'desconhecido' };
    }
    return { ok: true };
  } catch (e) {
    console.error(`[call-log] ${etapa}`, e);
    return { ok: false, etapa, codigo: 'excecao' };
  }
}

/** Cria a linha inicial (ringing). Idempotente por sip_call_id (ON CONFLICT DO NOTHING). */
export function logCallStart(args: BuildInsertArgs): Promise<ResultadoRegistro> {
  return executar('inicio', () =>
    tbl().upsert(buildCallLogInsert(args), { onConflict: 'provider,sip_call_id', ignoreDuplicates: true }));
}

/** Enriquece a linha inbound com BINA depois do insert inicial (sip_call_id já existe). */
export function enrichCallLog(sipCallId: string, party: ResolvedCallParty, recorded: boolean): Promise<ResultadoRegistro> {
  return executar('enriquecer', () => tbl().update({
    customer_user_id: party.customerUserId,
    match_confidence: party.matchConfidence,
    display_name: party.contactName ?? null,
    recorded,
  }).eq('sip_call_id', sipCallId).in('status', ['ringing', 'answered']));
}

/** Marca answered (condicional: só se ainda ringing — em multi-aba só quem atende ganha). */
export function logAnswered(sipCallId: string): Promise<ResultadoRegistro> {
  return executar('atendida', () => tbl().update({ status: 'answered', answered_at: new Date().toISOString() })
    .eq('sip_call_id', sipCallId).eq('status', 'ringing'));
}

/** Marca a linha como gravada (inbound atendido sempre grava — toca a Sara). */
export function markRecorded(sipCallId: string): Promise<ResultadoRegistro> {
  return executar('gravada', () => tbl().update({ recorded: true }).eq('sip_call_id', sipCallId));
}

/**
 * Fecha a chamada: ended (atendida) · rejected · failed (não chegou a discar: ramal/mic/INVITE
 * lançou depois do insert) · missed (não atendida). Só fecha linhas NÃO-terminais: preserva
 * rejected/missed/failed/busy/canceled/ended (um inbound já 'rejected' não vira 'missed' depois).
 */
export function logClosed(
  sipCallId: string,
  opts: { answered: boolean; rejected?: boolean; failed?: boolean; durationSeconds: number },
): Promise<ResultadoRegistro> {
  const status = opts.answered ? 'ended' : opts.rejected ? 'rejected' : opts.failed ? 'failed' : 'missed';
  return executar('fechar', () => tbl().update({
    status,
    ended_at: new Date().toISOString(),
    duration_seconds: opts.durationSeconds,
  }).eq('sip_call_id', sipCallId).in('status', ['ringing', 'answered']));
}

/** Marca perdidas como lidas (zera badge). */
export function acknowledgeMissed(farmerId: string): Promise<ResultadoRegistro> {
  return executar('ack', () => tbl().update({ acknowledged_at: new Date().toISOString() })
    .eq('farmer_id', farmerId).eq('direction', 'inbound').eq('status', 'missed').is('acknowledged_at', null));
}
