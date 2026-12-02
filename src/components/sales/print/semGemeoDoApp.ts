/**
 * Folha de impressão: o MESMO PV não sai duas vezes (leva 11, B1).
 *
 * O pedido que o app empurrou ao Omie (linha do APP) e o mesmo pedido trazido pelo importador (linha
 * IMPORTADA, `hash_payload omie_*`) são duas linhas de `sales_orders`. A importada é a autoridade (é o
 * que o Omie fatura) e a linha do app aponta para ela em `gemeo_importado_id`. A view `order_feed`
 * esconde a linha do app quando a gêmea está viva; aqui a régua é a mesma, sobre o que a folha leu:
 * a linha do app sai quando a gêmea está ENTRE as linhas carregadas (viva, vendida, do mesmo recorte).
 * Gêmea fora do recorte (apagada, cancelada, de outro dia) → a linha do app fica: o PV nunca some.
 */
export interface LinhaComGemeo {
  id: string;
  gemeo_importado_id?: string | null;
}

export function semLinhaDoAppComGemeo<T extends LinhaComGemeo>(linhas: readonly T[]): T[] {
  const ids = new Set(linhas.map((l) => l.id));
  return linhas.filter((l) => !(typeof l.gemeo_importado_id === 'string' && ids.has(l.gemeo_importado_id)));
}
