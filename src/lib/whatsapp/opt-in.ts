import { isMarketingOptInKeyword, isRejoinKeyword, isStopKeyword } from './stop-keyword';

export type OptInStatus = 'unknown' | 'opt_in' | 'opt_out';

/**
 * Próximo opt_in_status de uma conversa dado o estado atual e o corpo do inbound.
 * - "PARAR"/"SAIR"/... → opt_out (LGPD, tem precedência).
 * - opt_out é STICKY: mensagem comum não reverte. Só o próprio cliente sai, mandando "VOLTAR"
 *   (o staff não reverte: trigger trg_whatsapp_conversations_guarda_opt_in).
 * - opt_in permanece opt_in.
 * - unknown / vazio + primeira mensagem REAL do cliente (texto/áudio/imagem) → opt_in (a resposta É
 *   consentimento). Evento de sistema (`tipo` fora disso — reação, aviso, tipo desconhecido) NÃO é
 *   manifestação do cliente e não promove: o opt_in autoriza marketing pago (motor de rota, PR-6).
 */
const TIPOS_DO_CLIENTE = new Set(['text', 'audio', 'image']);
export function nextOptInStatus(current: string, body: string | null, tipo: string): OptInStatus {
  if (isStopKeyword(body)) return 'opt_out';
  if (current === 'opt_out') return isRejoinKeyword(body) ? 'opt_in' : 'opt_out';
  if (current === 'opt_in') return 'opt_in';
  return TIPOS_DO_CLIENTE.has(tipo) ? 'opt_in' : 'unknown';
}

export type DecisaoMarketing = 'gravar' | 'zerar' | 'manter';

/**
 * O que o inbound faz com o consentimento de OFERTAS na tabela única `whatsapp_consentimentos` (aceite EXPLÍCITO
 * de ofertas — decisão do founder 2026-12-11; tabela única 2026-12-12; espelho: whatsapp_inbound_registrar):
 * - PARAR (qualquer palavra de stop, no texto ou na legenda) → zerar = revogação durável do telefone:
 *   VOLTAR depois NÃO revive marketing (só um novo OFERTAS, posterior à revogação).
 * - OFERTAS em texto, com a conversa terminando em opt_in → gravar = aceite 'inbound_palavra'. Em opt_out o OFERTAS não vale:
 *   o único jeito de sair do opt_out é VOLTAR.
 * - qualquer outra mensagem → manter (responder ao atendimento não é aceite de ofertas).
 */
export function decisaoMarketing(current: string, body: string | null, tipo: string): DecisaoMarketing {
  if (isStopKeyword(body)) return 'zerar';
  if (tipo === 'text' && isMarketingOptInKeyword(body) && nextOptInStatus(current, body, tipo) === 'opt_in') return 'gravar';
  return 'manter';
}
