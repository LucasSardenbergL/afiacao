// src/lib/call-log/record.ts
import { supabase } from '@/integrations/supabase/client';
import { buildCallLogInsert, type BuildInsertArgs } from './build-insert';
import type { ResolvedCallParty } from './recording-policy';
import { STATUS_NAO_TERMINAIS, type StatusTerminal } from './desfecho';
import { isLensActive } from '@/lib/impersonation/lens-write-guard';
import type { QualidadeAmostrada } from '@/lib/sip/sip-client';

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
type EtapaRegistro = 'inicio' | 'enriquecer' | 'atendida' | 'gravada' | 'fechar' | 'ack' | 'vincular' | 'resultado' | 'qualidade';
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
  }).eq('sip_call_id', sipCallId).in('status', [...STATUS_NAO_TERMINAIS]));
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
 * Fecha a chamada com o status JÁ decidido (`desfecho.ts`): ended · missed · rejected · busy ·
 * failed · canceled. A5 (monotônico): só fecha linha NÃO-terminal (`ringing`/`answered`) — um
 * terminal nunca sobrescreve outro (o inbound já 'rejected' não vira 'missed'; o 'busy' não vira
 * 'failed' com o fim tardio de outra via). Quem decide o status é o caller; aqui só se grava.
 */
export function logClosed(
  sipCallId: string,
  opts: { status: StatusTerminal; durationSeconds: number },
): Promise<ResultadoRegistro> {
  return executar('fechar', () => tbl().update({
    status: opts.status,
    ended_at: new Date().toISOString(),
    duration_seconds: opts.durationSeconds,
  }).eq('sip_call_id', sipCallId).in('status', [...STATUS_NAO_TERMINAIS]));
}

/**
 * Dá baixa em perdidas ESPECÍFICAS (Fase 3, D7): só os ids pedidos, só da própria vendedora, só
 * recebida+perdida+não lida. Antes, abrir a aba Perdidas dava baixa em TODAS de uma vez — inclusive nas
 * que ninguém viu nem retornou.
 *
 * Conta as linhas afetadas (`.select('id')`): a RLS `call_log own update` recusa EM SILÊNCIO (0 linhas,
 * sem erro), então 0 linhas é falha visível (`zero_linhas`), nunca sucesso. Lista vazia é erro do caller.
 */
export async function acknowledgeMissedIds(farmerId: string, ids: readonly string[]): Promise<ResultadoRegistro> {
  if (ids.length === 0) return { ok: false, etapa: 'ack', codigo: 'sem_ids' };
  try {
    const { data, error } = await tbl().update({ acknowledged_at: new Date().toISOString() })
      .in('id', [...ids])
      .eq('farmer_id', farmerId).eq('direction', 'inbound').eq('status', 'missed').is('acknowledged_at', null)
      .select('id');
    if (error) {
      console.error('[call-log] ack', error);
      return { ok: false, etapa: 'ack', codigo: error.code ?? 'desconhecido' };
    }
    if (!Array.isArray(data) || data.length === 0) {
      console.error('[call-log] ack: 0 linhas atualizadas', { pedidas: ids.length });
      return { ok: false, etapa: 'ack', codigo: 'zero_linhas' };
    }
    return { ok: true };
  } catch (e) {
    console.error('[call-log] ack', e);
    return { ok: false, etapa: 'ack', codigo: 'excecao' };
  }
}

/**
 * Liga a linha do call_log à sessão `farmer_calls` que a MESMA ligação gerou (Fase 3, A9). Antes a
 * coluna existia desde a criação da tabela e nada a escrevia: o histórico não sabia qual conversa era
 * de qual ligação. Só preenche quem ainda não tem vínculo (nunca troca uma sessão por outra).
 *
 * Conta as linhas (`.select('id')`): a RLS `call_log own update` recusa EM SILÊNCIO, então 0 linhas é
 * falha visível (`zero_linhas`), nunca sucesso. Guarda só o id: o conteúdo segue na `farmer_calls`,
 * sob o expurgo de 90 dias de lá (o vínculo não retém nada que o expurgo apaga).
 */
export async function vincularFarmerCall(sipCallId: string, farmerCallId: string): Promise<ResultadoRegistro> {
  try {
    const { data, error } = await tbl().update({ farmer_call_id: farmerCallId })
      .eq('sip_call_id', sipCallId).is('farmer_call_id', null)
      .select('id');
    if (error) {
      console.error('[call-log] vincular', error);
      return { ok: false, etapa: 'vincular', codigo: error.code ?? 'desconhecido' };
    }
    if (!Array.isArray(data) || data.length === 0) {
      console.error('[call-log] vincular: 0 linhas atualizadas');
      return { ok: false, etapa: 'vincular', codigo: 'zero_linhas' };
    }
    return { ok: true };
  } catch (e) {
    console.error('[call-log] vincular', e);
    return { ok: false, etapa: 'vincular', codigo: 'excecao' };
  }
}

/**
 * Resultado comercial da ligação encerrada (Fase 5.4, E6): o vocabulário é o `DESFECHOS` do plano
 * tático (os mesmos 5 valores do CHECK do banco). `null` desmarca: zera o resultado E o instante,
 * porque o CHECK de par exige os dois juntos (ou nenhum).
 *
 * - Lente "Ver como": recusa na FONTE (`lente`), sem tocar o banco — quem chama avisa.
 * - Filtra pela linha da PRÓPRIA vendedora (`farmer_id` = sessão real, nunca o id do alvo da lente).
 * - Conta as linhas (`.select('id')`): a RLS `call_log own update` recusa EM SILÊNCIO, então 0 linhas
 *   é falha visível (`zero_linhas`), nunca sucesso. Sem a coluna, o PostgREST devolve 42703 → falha.
 */
export async function registrarResultadoComercial(
  farmerId: string,
  sipCallId: string,
  resultado: string | null,
): Promise<ResultadoRegistro> {
  if (isLensActive()) return { ok: false, etapa: 'resultado', codigo: 'lente' };
  try {
    const { data, error } = await tbl().update({
      resultado_comercial: resultado,
      resultado_registrado_em: resultado === null ? null : new Date().toISOString(),
    })
      .eq('sip_call_id', sipCallId).eq('farmer_id', farmerId)
      .select('id');
    if (error) {
      console.error('[call-log] resultado', error);
      return { ok: false, etapa: 'resultado', codigo: error.code ?? 'desconhecido' };
    }
    if (!Array.isArray(data) || data.length === 0) {
      console.error('[call-log] resultado: 0 linhas atualizadas');
      return { ok: false, etapa: 'resultado', codigo: 'zero_linhas' };
    }
    return { ok: true };
  } catch (e) {
    console.error('[call-log] resultado', e);
    return { ok: false, etapa: 'resultado', codigo: 'excecao' };
  }
}

/**
 * Qualidade do áudio da ligação atendida (Fase 6, G2): a última amostra do `getStats()` vai para
 * `call_log.qualidade_audio` (+ instante; o CHECK de par exige os dois). Escrita ÚNICA
 * (`qualidade_audio IS NULL`) e na linha da PRÓPRIA vendedora (sessão real, nunca o alvo da lente).
 * Lente recusa na fonte. 0 linhas = `zero_linhas`. Sem a coluna (migration não aplicada) → 42703.
 * Quem chama NÃO toasta: é diagnóstico, não o registro da ligação.
 */
export async function registrarQualidade(
  farmerId: string,
  sipCallId: string,
  qualidade: QualidadeAmostrada,
): Promise<ResultadoRegistro> {
  if (isLensActive()) return { ok: false, etapa: 'qualidade', codigo: 'lente' };
  try {
    const { data, error } = await tbl().update({
      qualidade_audio: qualidade,
      qualidade_registrada_em: new Date().toISOString(),
    })
      .eq('sip_call_id', sipCallId).eq('farmer_id', farmerId).is('qualidade_audio', null)
      .select('id');
    if (error) {
      console.error('[call-log] qualidade', error);
      return { ok: false, etapa: 'qualidade', codigo: error.code ?? 'desconhecido' };
    }
    if (!Array.isArray(data) || data.length === 0) return { ok: false, etapa: 'qualidade', codigo: 'zero_linhas' };
    return { ok: true };
  } catch (e) {
    console.error('[call-log] qualidade', e);
    return { ok: false, etapa: 'qualidade', codigo: 'excecao' };
  }
}
