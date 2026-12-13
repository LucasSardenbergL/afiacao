// src/lib/call-log/busca-digitos.ts
import { ilikeContainsPattern } from '@/lib/postgrest';

/** Abaixo disto a busca casaria quase tudo: a lista fica sem filtro (e a tela pede mais dígitos). */
export const MIN_DIGITOS_BUSCA = 3;

/**
 * Dígitos de busca do histórico (Fase 3, D11). Casa contra `call_log.phone_normalized`, que guarda
 * SÓ dígitos e SEM o 55 (ver `normalizeBrPhone`) — por isso a busca descarta formatação ("(11) 9…",
 * "99999-9999") e o prefixo +55 de quem colou o número internacional.
 *
 * `null` = não filtra: termo sem dígitos suficientes. Letras não viram busca por nome aqui — o nome é
 * resolvido na leitura (D3) e não existe no banco para filtrar.
 */
export function digitosDeBusca(termo: string): string | null {
  let d = termo.replace(/\D/g, '');
  if (d.length > 11 && d.startsWith('55')) d = d.slice(2);
  return d.length >= MIN_DIGITOS_BUSCA ? d : null;
}

/**
 * Padrão `%dígitos%` para `.like('phone_normalized', …)`, montado pelo helper de `@/lib/postgrest`
 * (nunca template cru). `null` = não aplicar o filtro.
 */
export function padraoBuscaTelefone(termo: string): string | null {
  const d = digitosDeBusca(termo);
  return d ? ilikeContainsPattern(d) : null;
}
