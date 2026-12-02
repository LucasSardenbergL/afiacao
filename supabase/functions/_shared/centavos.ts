// Centavos de uma LINHA, half-up na 2ª casa — a régua do total do pedido (leva 11, B3).
//
// O Omie arredonda por linha: o total do PV (e o título que vira) é Σ round(linha, 2), não
// round(Σ linhas, 2). Medido em prod 2026-12-02: dos importados com todas as linhas apuradas, 16
// tinham R$ 0,01 de diferença entre os dois jeitos, e onde havia título do financeiro ele batia
// com a soma por linha. Mesma conta de `centavos` em omie-vendas-sync/revisao-credito.ts e de
// `centavosDaLinha` em src/components/salesOrderEdit/priceGuard.ts (a tela).
//
// Via TEXTO decimal: `Math.round(1.005 * 100)` dá 100 (ponto flutuante); aqui dá 101.
// Puro (zero Deno/DB): provado por `deno test supabase/functions/_shared/centavos_test.ts`.

export function centavos(x: number): number {
  if (!Number.isFinite(x)) return Number.NaN;
  if (x < 0) return -centavos(-x);
  const [inteiro, frac] = x.toFixed(6).split(".");
  return Number(inteiro) * 100 + Number(frac.slice(0, 2)) + (Number(frac[2]) >= 5 ? 1 : 0);
}
