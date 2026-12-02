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

// ── Dono único do total da linha (Onda 3 da rodada 3 do Novo Pedido, 2026-12-02) ──────────────────────────────
// Regra decidida pelo founder em 24/11: linha = round(q × v − desconto, 2), meio centavo para LONGE do zero, e o total
// do pedido é a SOMA das linhas já arredondadas — o `round(numeric, 2)` do Postgres (`public.valor_da_linha`), do Omie
// e do gate de crédito. Aqui a conta é sobre o decimal EXATO de cada operando (o texto mais curto de `String(x)`, que é
// exatamente o que o JSON leva e o Postgres lê em `(it->>'q')::numeric`), em inteiros BigInt — sem ponto flutuante no
// meio. Por isso a API recebe quantidade e unitário SEPARADOS: `centavos(q * v)` já chega estragado (1,5 × 2,01 vira
// 3.0149999999999997 antes de qualquer arredondamento — Codex, desenho da Onda 3). E o `toFixed(9)` acima arredonda
// DUAS vezes quando o produto tem mais de 9 casas exatas (1,0229 × 1,080262 = 1,1049999998 → 1,11; o Postgres dá 1,10).
// Fatia F1 é ADITIVA: nenhum consumidor usa isto ainda; `centavos`/`valorDaLinha` acima seguem como estão até a F3.
// Espelho VERBATIM em `src/lib/pedido/centavos.ts` (Deno não importa de src/); paridade de texto e de comportamento em
// `src/lib/pedido/__tests__/centavos.test.ts`; paridade com o SQL, EXECUTANDO, em `db/test-centavos-paridade.sh`.
// Ausente ≠ zero: operando não finito (NaN/Infinity/undefined coagido) devolve NaN, nunca 0.

// MIRROR-START centavos-exato
/** Decimal exato do texto mais curto de `x`: valor = m × 10^-e (e ≥ 0). Não finito → null. */
function decimalExato(x: number): { m: bigint; e: number } | null {
  if (typeof x !== "number" || !Number.isFinite(x)) return null;
  const [base, expoente] = String(x).toLowerCase().split("e");
  const negativo = base.startsWith("-");
  const [inteiro, fracao = ""] = (negativo ? base.slice(1) : base).split(".");
  let m = BigInt(inteiro + fracao);
  let e = fracao.length - (expoente ? Number(expoente) : 0);
  if (e < 0) {
    m *= 10n ** BigInt(-e);
    e = 0;
  }
  return { m: negativo ? -m : m, e };
}

/** m × 10^-e em centavos inteiros, meio centavo para longe do zero. Fora do inteiro seguro → NaN. */
function paraCentavos(m: bigint, e: number): number {
  let c: bigint;
  if (e <= 2) {
    c = m * 10n ** BigInt(2 - e);
  } else {
    const divisor = 10n ** BigInt(e - 2);
    const absoluto = m < 0n ? -m : m;
    let q = absoluto / divisor;
    if ((absoluto % divisor) * 2n >= divisor) q += 1n;
    c = m < 0n ? -q : q;
  }
  const teto = BigInt(Number.MAX_SAFE_INTEGER);
  if (c > teto || c < -teto) return Number.NaN;
  return Number(c);
}

/** Centavos inteiros de UM valor (cabeçalho gravado, unitário), pelo decimal exato. */
export function centavosDoValor(x: number): number {
  const d = decimalExato(x);
  return d ? paraCentavos(d.m, d.e) : Number.NaN;
}

/** Centavos inteiros da LINHA: round(q × v − desconto, 2) sobre os decimais exatos — o `valor_da_linha` do SQL. */
export function centavosDaLinhaExata(quantidade: number, unitario: number, desconto = 0): number {
  const q = decimalExato(quantidade);
  const v = decimalExato(unitario);
  const d = decimalExato(desconto);
  if (!q || !v || !d) return Number.NaN;
  let m = q.m * v.m;
  let e = q.e + v.e;
  let dm = d.m;
  if (d.e > e) {
    m *= 10n ** BigInt(d.e - e);
    e = d.e;
  } else {
    dm *= 10n ** BigInt(e - d.e);
  }
  return paraCentavos(m - dm, e);
}

/** Total do pedido em centavos: soma das linhas já arredondadas. Uma linha ilegível → NaN (nunca soma parcial). */
export function somaDasLinhasEmCentavos<T>(
  itens: ReadonlyArray<T>,
  linha: (item: T) => readonly [number, number] | readonly [number, number, number],
): number {
  let total = 0;
  for (const item of itens) {
    const [quantidade, unitario, desconto = 0] = linha(item);
    const c = centavosDaLinhaExata(quantidade, unitario, desconto);
    if (Number.isNaN(c)) return Number.NaN;
    total += c;
  }
  return Number.isSafeInteger(total) ? total : Number.NaN;
}
// MIRROR-END centavos-exato
