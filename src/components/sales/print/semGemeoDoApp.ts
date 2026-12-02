/**
 * Folha de impressão: o MESMO PV não sai duas vezes, nem sai pelo recibo velho do app (leva 11, B1).
 *
 * O pedido que o app empurrou ao Omie (linha do APP: `hash_payload` nulo, com `omie_pedido_id`) e o mesmo
 * pedido trazido pelo importador (linha IMPORTADA, hash canônico `omie_<conta>_<pid>`) são duas linhas de
 * `sales_orders`. A importada é a autoridade (é o que o Omie fatura). A view `order_feed` esconde a linha do
 * app quando o PV tem importada VIVA; a folha aplica a MESMA régua, mas a decisão não pode depender do
 * recorte do dia nem do filtro de status (revisão Codex): uma importada CANCELADA ou de OUTRO dia também
 * descarta o recibo do app — senão ele sairia como venda, com cliente/preço antigos. Por isso quem decide é
 * o conjunto de hashes de importadas vivas, lido à parte (sem filtro de dia/status), não as linhas da folha.
 */
export interface LinhaDaFolha {
  account?: string | null;
  omie_pedido_id?: number | null;
  hash_payload?: string | null;
}

/** Hash canônico da importada do PV de uma linha do APP; `null` se a linha não é do app ou não tem pid. */
export function hashDaImportadaDoRecibo(l: LinhaDaFolha): string | null {
  if (l.hash_payload !== null && l.hash_payload !== undefined) return null;
  if (typeof l.omie_pedido_id !== 'number' || typeof l.account !== 'string' || l.account === '') return null;
  return `omie_${l.account}_${l.omie_pedido_id}`;
}

/** Tira a linha do app cujo PV tem importada viva (`hashesVivos`: hashes de importadas com deleted_at nulo). */
export function semReciboComImportadaViva<T extends LinhaDaFolha>(linhas: readonly T[], hashesVivos: ReadonlySet<string>): T[] {
  return linhas.filter((l) => {
    const h = hashDaImportadaDoRecibo(l);
    return h === null || !hashesVivos.has(h);
  });
}
