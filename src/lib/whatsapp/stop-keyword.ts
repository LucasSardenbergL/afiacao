const STOP = new Set(['PARAR', 'SAIR', 'STOP', 'CANCELAR', 'DESCADASTRAR']);

export function isStopKeyword(body: string | null | undefined): boolean {
  if (!body) return false;
  // só dispara quando a mensagem É a palavra (1 token), não quando aparece numa frase.
  const t = body
    .normalize('NFD').replace(/[̀-ͯ]/g, '')
    .toUpperCase().replace(/[^A-Z\s]/g, '').trim();
  return STOP.has(t);
}

/**
 * Aceite (OFERTAS/VOLTAR) é a mensagem EXATA: espaços nas pontas, caixa e acento normalizados — e NADA de
 * pontuação ou emoji ("OFERTAS?" é pergunta, "OFERTAS 👎" é recusa). A revogação (isStopKeyword) é tolerante
 * de propósito: revogar a mais nunca manda mensagem a quem não quer. Autoridade: o SQL
 * whatsapp_inbound_registrar (migration 20261213120000); isto é a regra legível + teste.
 */
function palavraExata(body: string | null | undefined): string {
  return String(body ?? '').replace(/^\s+|\s+$/g, '')
    .normalize('NFD').replace(/[\u0300-\u036f]/g, '').toUpperCase();
}

/** "OFERTAS" (a mensagem inteira, exata) — o aceite EXPLÍCITO de ofertas (whatsapp_consentimentos, motor de rota PR-6). */
export function isMarketingOptInKeyword(body: string | null | undefined): boolean {
  return palavraExata(body) === 'OFERTAS';
}

/** "VOLTAR" (a mensagem inteira, exata) — o único jeito de o cliente sair do opt_out. */
export function isRejoinKeyword(body: string | null | undefined): boolean {
  return palavraExata(body) === 'VOLTAR';
}
