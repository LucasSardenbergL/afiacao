// Veredito de UMA página do PesquisarPedCompra (OBEN) — puro. Codex retroativo do #4847 (2026-12-26): `pedidos_pesquisa ?? []`
// lia como "página vazia = fim" uma resposta 200 SEM a lista (faultcode sem faultstring, `{}`), e o pendente parcial
// saía confiável → o motor recomprava o que faltou. "Não consegui ler" nunca é "acabou".
//
// Fim legítimo, só estes dois: a fault canônica de "sem registros", ou a lista PRESENTE e vazia — e nenhum deles antes do
// maior total de páginas já declarado (vazia NA última declarada segue valendo como fim, a régua do avaliarPagina). O nTotalPaginas é PISO (sub-reporta): prova que falta, nunca que acabou.

export interface RespostaPedidos<P> {
  pedidos_pesquisa?: P[];
  nTotalPaginas?: number;
  faultstring?: string;
  faultcode?: string;
}

export type VereditoPedidos<P> = { fim: true; piso: number } | { fim: false; piso: number; pedidos: P[] };

export function avaliarPaginaPedidos<P>(
  resp: RespostaPedidos<P> | null | undefined,
  pagina: number,
  /** Maior total de páginas declarado até aqui no run (0 = nenhum). */
  pisoAnterior: number,
  fimSemRegistros: RegExp,
): VereditoPedidos<P> {
  const declarado = Number(resp?.nTotalPaginas);
  const piso = Number.isSafeInteger(declarado) && declarado > pisoAnterior ? declarado : pisoAnterior;
  const fim = (): VereditoPedidos<P> => {
    if (pagina < piso) {
      throw new Error(`PesquisarPedCompra: PAGINA_ANTES_DO_FIM — a página ${pagina} de ${piso} declaradas veio sem pedidos (retrato parcial)`);
    }
    return { fim: true, piso };
  };
  if (resp?.faultstring) {
    if (fimSemRegistros.test(resp.faultstring)) return fim();
    throw new Error(`PesquisarPedCompra fault: ${resp.faultstring}`);
  }
  if (resp?.faultcode) throw new Error(`PesquisarPedCompra fault sem texto: ${resp.faultcode}`);
  const pedidos = resp?.pedidos_pesquisa;
  if (!Array.isArray(pedidos)) {
    throw new Error(`PesquisarPedCompra: RESPOSTA_SEM_LISTA — a página ${pagina} veio sem pedidos_pesquisa (malformada ≠ fim)`);
  }
  return pedidos.length === 0 ? fim() : { fim: false, piso, pedidos };
}
