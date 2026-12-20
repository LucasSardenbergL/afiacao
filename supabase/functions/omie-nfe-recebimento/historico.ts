/**
 * Leitura paginada do histórico de escrita (Codex 1.5-B P2 7ª rodada): a pendência de consulta grava 2 linhas por
 * execução, e uma página única de 1.000 travava a NF para sempre. Página vazia = fim. Leitura incompleta (erro,
 * resposta sem linhas, teto de páginas) LANÇA: o fluxo recusa, nunca decide sobre histórico parcial.
 */
const HISTORICO_PAGINA = 1000;
const HISTORICO_MAX_PAGINAS = 40;

type BuscarPagina = (de: number, ate: number) => PromiseLike<{ data: unknown; error: { message: string } | null }>;

export async function lerHistoricoPaginado<T>(buscar: BuscarPagina, pagina = HISTORICO_PAGINA, maxPaginas = HISTORICO_MAX_PAGINAS): Promise<T[]> {
  // Fim SÓ em página vazia, avançando pelo que de fato veio (Codex 1.5-B P1.3 8ª rodada): com `max-rows` do
  // servidor abaixo de `pagina`, uma página "curta" não é o fim. O teto de páginas continua lançando.
  const linhas: T[] = [];
  for (let p = 0; ; p++) {
    if (p >= maxPaginas) throw new Error("nfe_efetivacao_tentativas: histórico acima do teto");
    const de = linhas.length;
    const { data, error } = await buscar(de, de + pagina - 1);
    if (error) throw new Error(`nfe_efetivacao_tentativas: ${error.message}`);
    if (!Array.isArray(data)) throw new Error("nfe_efetivacao_tentativas: resposta sem linhas");
    if (data.length === 0) return linhas;
    linhas.push(...(data as T[]));
  }
}
