// Cor de TESTE da fábrica (founder, 2026-12-10): "CK" como PALAVRA no código da cor
// (ex.: `26.0349.CK.FO20 - BS`, `25.1839.CK.FO50`) é formulação interna de teste do
// SayerSystem, não fórmula final — não se vende no balcão. A fonte cria e retira essas
// cores sem aviso (o alerta "fonte retirou cores com carimbo da Fase 5" de 2026-12-10
// era só isso).
//
// PALAVRA, não substring: "BERNECK" contém "CK" e é cor de verdade (medido em prod:
// 255 cores com o token, 257 com a substring — a diferença são as BERNECK).
// Caixa ALTA fixa: em prod não há "ck" minúsculo como token.
//
// O filtro é das BUSCAS do balcão (server-side, para o `limit` não ser comido por CK).
// A view `v_tint_formula_canonica`, os gates de preço e o catálogo admin seguem vendo
// tudo — esconder ≠ apagar. Se um dia a Oben aplicar uma tinta CK a pedido, é tirar
// o filtro daqui (sem migration).

/** Regex POSIX — o mesmo texto vale no Postgres (`~`, via PostgREST `match`) e no JS. */
export const PADRAO_COR_TESTE_FABRICA = '(^|[^A-Za-z0-9])CK([^A-Za-z0-9]|$)';

const RE = new RegExp(PADRAO_COR_TESTE_FABRICA);

export function ehCorDeTesteDaFabrica(corId: string | null | undefined): boolean {
  return corId != null && RE.test(corId);
}

/** Aplica o filtro "sem cor de teste" numa query PostgREST que tem `cor_id`. */
export function semCorDeTesteDaFabrica<Q extends { not: (coluna: 'cor_id', op: 'match', valor: string) => Q }>(
  q: Q,
): Q {
  return q.not('cor_id', 'match', PADRAO_COR_TESTE_FABRICA);
}
