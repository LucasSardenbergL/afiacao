/**
 * Contagem de um `select(…, { count: 'exact', head: true })` — ou uma exceção.
 *
 * `return count ?? 0` esconde DOIS defeitos: o erro descartado (a query fica `success` com 0) e o
 * `count` nulo sem erro, que é ausência de dado e não zero medido. Lançar nos dois é a pré-condição
 * para `estadoDeLeitura`/`<KpiContagem>`/`faceDoBadge` conseguirem dizer "não consegui contar".
 */
export function contagemOuErro(r: { count: number | null; error: unknown }, oque: string): number {
  if (r.error) throw r.error;
  if (r.count == null) throw new Error(`contagem ausente: ${oque}`);
  return r.count;
}
