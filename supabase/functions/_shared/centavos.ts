// Centavos inteiros, arredondados half-up na 2ª casa, por LINHA — a régua do total de pedido (revisão final /sales,
// leva 11, P2-4: o Omie arredonda cada item e soma; somar o bruto e arredondar no fim dava 1 centavo de diferença).
// Puro (zero Deno/DB). Morava em omie-vendas-sync/revisao-credito.ts; subiu para cá porque o canon do pedido
// (`./omie-pedido.ts`, usado também pelo sync-reprocess) passou a precisar dele.

/**
 * Centavos com arredondamento half-up na 2ª casa, por LINHA (o mesmo `round(q × v, 2)` do Postgres).
 * Via texto decimal: `Math.round(1.005 * 100)` dá 100 (ponto flutuante); aqui dá 101.
 * 9 casas, não 6 (Codex, diff da leva 11): com 6, `1,003 × 1,6999 = 1,7049997` virava "1.705000" e subia para
 * 1,71 — arredondamento DUPLO; o Postgres, sobre o decimal exato, dá 1,70. Qtd (≤ 4 casas) × preço (≤ 4 casas)
 * tem no máximo 8 casas exatas; a 9ª só absorve o ruído do ponto flutuante.
 */
export function centavos(x: number): number {
  if (!Number.isFinite(x)) return Number.NaN;
  if (x < 0) return -centavos(-x);
  const [inteiro, frac] = x.toFixed(9).split(".");
  return Number(inteiro) * 100 + Number(frac.slice(0, 2)) + (Number(frac[2]) >= 5 ? 1 : 0);
}

/** Valor da linha em reais, arredondado a centavos (`centavos(q × p) / 100`). */
export function valorDaLinha(quantidade: number, preco: number): number {
  return centavos(quantidade * preco) / 100;
}
