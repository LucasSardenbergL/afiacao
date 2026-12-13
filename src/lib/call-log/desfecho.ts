// src/lib/call-log/desfecho.ts
/**
 * Desfecho da ligação — a VERDADE que o `call_log` grava (Fase 4, PR 4.2: A6, A10).
 *
 * Antes: toda falha do JsSIP virava "Falhou" com o toast em inglês "Call failed: Busy", e a ligação
 * que caía na caixa postal contava como atendida (`answered = duração > 0`). O status do `call_log`
 * é o que mede o piloto (critério de saída: bater com o extrato da Nvoip) — então ele não pode mentir.
 *
 * Puro (sem JsSIP, sem Supabase): o SipClient e o contexto só consultam.
 */

/** Status terminal aceito pelo enum `public.call_status` (conferido na produção em 2026-12-13). */
export type StatusTerminal = 'ended' | 'missed' | 'rejected' | 'busy' | 'failed' | 'canceled';

/** Status que ainda podem avançar. Todo fechamento filtra por eles (A5: terminal não sobrescreve terminal). */
export const STATUS_NAO_TERMINAIS = ['ringing', 'answered'] as const;

/**
 * A10: abaixo disto, a ligação "aceita" não conta como atendida. A caixa postal da operadora atende
 * (200 OK) e a vendedora desliga em segundos ao ouvir a gravação; uma conversa real não cabe em 3s.
 */
export const MIN_SEGUNDOS_ATENDIDA = 3;

/** Estado da ligação no SipClient depois de uma falha (o contexto traduz para o estado público). */
export type EstadoFalha = 'busy' | 'noanswer' | 'canceled' | 'failed';

export interface DesfechoFalha {
  estado: EstadoFalha;
  /** O que o `call_log` grava. `noanswer` → `missed` (o enum não tem `noanswer`; a feita "missed" é "não atendida" na UI). */
  status: StatusTerminal;
  /** Mensagem para a vendedora, em pt-BR. `null` = não é erro (ela mesma cancelou). */
  mensagem: string | null;
}

// Causas do JsSIP (JsSIP.C.causes). Só as que mudam o desfecho; o resto é `failed` com mensagem genérica.
const CAUSAS: Record<string, DesfechoFalha> = {
  Busy: { estado: 'busy', status: 'busy', mensagem: 'O número está ocupado.' },
  Rejected: { estado: 'busy', status: 'rejected', mensagem: 'O cliente recusou a ligação.' },
  'No Answer': { estado: 'noanswer', status: 'missed', mensagem: 'O cliente não atendeu.' },
  'Request Timeout': { estado: 'noanswer', status: 'missed', mensagem: 'O cliente não atendeu.' },
  Unavailable: { estado: 'noanswer', status: 'missed', mensagem: 'O número está indisponível ou fora de área.' },
  Canceled: { estado: 'canceled', status: 'canceled', mensagem: null },
  'Not Found': { estado: 'failed', status: 'failed', mensagem: 'Número não encontrado. Confira o telefone.' },
  'Address Incomplete': { estado: 'failed', status: 'failed', mensagem: 'Número incompleto. Confira o telefone.' },
  'User Denied Media Access': { estado: 'failed', status: 'failed', mensagem: 'O navegador bloqueou o microfone.' },
};

/** Traduz a causa de um `failed` do JsSIP. Causa desconhecida ou ausente → `failed`, nunca "atendida". */
export function classificarFalha(causa: string | null | undefined): DesfechoFalha {
  const conhecido = causa ? CAUSAS[causa] : undefined;
  if (conhecido) return conhecido;
  return {
    estado: 'failed',
    status: 'failed',
    mensagem: causa ? `A ligação não completou (${causa}).` : 'A ligação não completou.',
  };
}

/** A10: atendida = aceita E durou o mínimo. Duração ausente nunca vira "atendida". */
export function foiAtendida(conversa: { aceita: boolean; duracaoSegundos: number | null }): boolean {
  return conversa.aceita && conversa.duracaoSegundos !== null && conversa.duracaoSegundos >= MIN_SEGUNDOS_ATENDIDA;
}

/**
 * Status de fechamento da ligação FEITA.
 * - atendida (A10) → `ended`
 * - aceita mas curta (caixa postal) → `missed` ("não atendida")
 * - não aceita e a vendedora desligou → `canceled`
 * - não aceita por falha do JsSIP → o status da causa (A6)
 */
export function statusFechamentoSaida(opts: {
  aceita: boolean;
  duracaoSegundos: number | null;
  falha: DesfechoFalha | null;
}): StatusTerminal {
  if (foiAtendida(opts)) return 'ended';
  if (opts.aceita) return 'missed';
  if (opts.falha) return opts.falha.status;
  return 'canceled';
}
