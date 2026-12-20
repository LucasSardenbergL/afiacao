/**
 * Leitura paginada do histórico de escrita (Codex 1.5-B P2 7ª rodada): a pendência de consulta grava 2 linhas por
 * execução, e uma página única de 1.000 travava a NF para sempre. Página curta = fim. Leitura incompleta (erro,
 * resposta sem linhas, teto de páginas) LANÇA: o fluxo recusa, nunca decide sobre histórico parcial.
 */
const HISTORICO_PAGINA = 1000;
const HISTORICO_MAX_PAGINAS = 20;

type BuscarPagina = (de: number, ate: number) => Promise<{ data: unknown; error: { message: string } | null }>;

export async function lerHistoricoPaginado<T>(buscar: BuscarPagina, pagina = HISTORICO_PAGINA, maxPaginas = HISTORICO_MAX_PAGINAS): Promise<T[]> {
  const linhas: T[] = [];
  for (let p = 0; ; p++) {
    if (p >= maxPaginas) throw new Error("nfe_efetivacao_tentativas: histórico acima do teto");
    const de = p * pagina;
    const { data, error } = await buscar(de, de + pagina - 1);
    if (error) throw new Error(`nfe_efetivacao_tentativas: ${error.message}`);
    if (!Array.isArray(data)) throw new Error("nfe_efetivacao_tentativas: resposta sem linhas");
    linhas.push(...(data as T[]));
    if (data.length < pagina) return linhas;
  }
}
