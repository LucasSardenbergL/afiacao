/**
 * Cadência de leitura de "Gerir pedidos" (revisão Codex 2026-12-19, velocidade).
 *
 * O Realtime de `pedido_compra_sugerido` é quem atualiza a tela: a geração, o disparo e o retorno do
 * portal mudam o pedido por fora, e o evento revalida. O polling vira CONTINGÊNCIA — espaçado enquanto
 * o canal está de pé, e de volta à cadência curta de antes quando ele cai (CHANNEL_ERROR, TIMED_OUT,
 * CLOSED) ou ainda não conectou. Assim a tela nunca fica velha calada: sem Realtime, ela repola como
 * sempre repolou.
 */

/** Prefixo das chaves da tela (mutations invalidam por ele inteiro — isso não muda). */
export const PREFIXO_PEDIDOS_CICLO = 'pedidos-ciclo';

/**
 * Chaves sob o prefixo que NÃO dependem de `pedido_compra_sugerido` nem são escritas pela geração do
 * ciclo — um evento de pedido não as muda, então o Realtime não as recarrega:
 * - `pos-marcador`: último run válido do sync de POs do Omie (`reposicao_pos_marcador`).
 * - `po-a-baixar`: PO × NF do Omie e a sombra do recebimento (`reposicao_po_a_baixar_v2`).
 * Lista de EXCLUSÃO de propósito: chave nova sob o prefixo entra no Realtime por padrão — errar para o
 * lado de recarregar a mais, nunca para o de mostrar dado velho.
 */
const FORA_DO_REALTIME_DE_PEDIDO: ReadonlySet<string> = new Set(['pos-marcador', 'po-a-baixar']);

/** A query é afetada por um evento de `pedido_compra_sugerido`? (predicate de `invalidateQueries`). */
export function afetadaPorEventoDePedido(queryKey: readonly unknown[]): boolean {
  if (queryKey[0] !== PREFIXO_PEDIDOS_CICLO) return false;
  const sub = queryKey[1];
  return !(typeof sub === 'string' && FORA_DO_REALTIME_DE_PEDIDO.has(sub));
}

/** Polling de contingência enquanto o Realtime está conectado. */
export const INTERVALO_COM_REALTIME_MS = 5 * 60_000;

/**
 * Intervalo de polling de uma leitura coberta pelo Realtime: espaçado com o canal de pé; a cadência
 * curta de antes (`semRealtimeMs`) quando o canal caiu ou ainda não conectou.
 */
export function intervaloDeContingencia(realtimeConectado: boolean, semRealtimeMs: number): number {
  return realtimeConectado ? Math.max(semRealtimeMs, INTERVALO_COM_REALTIME_MS) : semRealtimeMs;
}
