// ── Dono único do total da linha (Onda 3 da rodada 3 do Novo Pedido, 2026-12-02) ──────────────────────────────
// Regra decidida pelo founder em 24/11: linha = round(q × v − desconto, 2), meio centavo para LONGE do zero, e o total
// do pedido é a SOMA das linhas já arredondadas — o `round(numeric, 2)` do Postgres (`public.valor_da_linha`), do Omie
// e do gate de crédito. Aqui a conta é sobre o decimal EXATO de cada operando (o texto mais curto de `String(x)`, que é
// exatamente o que o JSON leva e o Postgres lê em `(it->>'q')::numeric`), em inteiros BigInt — sem ponto flutuante no
// meio. Por isso a API recebe quantidade e unitário SEPARADOS: `centavos(q * v)` já chega estragado (1,5 × 2,01 vira
// 3.0149999999999997 antes de qualquer arredondamento — Codex, desenho da Onda 3). E o `toFixed(9)` de `./centavos.ts` arredonda
// DUAS vezes quando o produto tem mais de 9 casas exatas (1,0229 × 1,080262 = 1,1049999998 → 1,11; o Postgres dá 1,10).
// Fatia F1 foi ADITIVA; o 1º leitor de edge foi `./desconto-omie.ts` (`receitaLiquidaItem`, #4426). A fatia dos
// escritores (2026-12-04) trocou os escritores do cabeçalho (`./omie-pedido.ts`, e no `omie-vendas-sync` a edição, o
// recibo da releitura e o gate de crédito) e APOSENTOU `./centavos.ts` (o `toFixed(9)`): este é o dono único.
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

/** m × 10^-e arredondado a centavos inteiros (BigInt), meio centavo para longe do zero. */
function arredondarCentavos(m: bigint, e: number): bigint {
  if (e <= 2) return m * 10n ** BigInt(2 - e);
  const divisor = 10n ** BigInt(e - 2);
  const absoluto = m < 0n ? -m : m;
  let q = absoluto / divisor;
  if ((absoluto % divisor) * 2n >= divisor) q += 1n;
  return m < 0n ? -q : q;
}

/** Centavos BigInt → number; fora do inteiro seguro → NaN (nunca um número arredondado pelo double). */
function centavosSeguros(c: bigint | null): number {
  if (c === null) return Number.NaN;
  const teto = BigInt(Number.MAX_SAFE_INTEGER);
  if (c > teto || c < -teto) return Number.NaN;
  return Number(c);
}

/** Linha em centavos BigInt, ou null se algum operando não é número finito. */
function linhaEmCentavos(quantidade: number, unitario: number, desconto: number): bigint | null {
  const q = decimalExato(quantidade);
  const v = decimalExato(unitario);
  const d = decimalExato(desconto);
  if (!q || !v || !d) return null;
  let m = q.m * v.m;
  let e = q.e + v.e;
  let dm = d.m;
  if (d.e > e) {
    m *= 10n ** BigInt(d.e - e);
    e = d.e;
  } else {
    dm *= 10n ** BigInt(e - d.e);
  }
  return arredondarCentavos(m - dm, e);
}

/** Centavos inteiros de UM valor (cabeçalho gravado, unitário), pelo decimal exato. */
export function centavosDoValor(x: number): number {
  const d = decimalExato(x);
  return centavosSeguros(d ? arredondarCentavos(d.m, d.e) : null);
}

/**
 * Centavos inteiros da LINHA: round(q × v − desconto, 2) sobre os decimais exatos — o `valor_da_linha` do SQL.
 * `desconto` omitido vale 0; `null`/NaN explícito é AUSENTE e devolve NaN, como o STRICT do SQL devolve NULL — quem lê
 * uma chave de desconto que pode faltar decide o default ANTES de chamar (ausente ≠ zero).
 */
export function centavosDaLinhaExata(quantidade: number, unitario: number, desconto = 0): number {
  return centavosSeguros(linhaEmCentavos(quantidade, unitario, desconto));
}

/**
 * Total do pedido em centavos: soma das linhas já arredondadas, acumulada em BigInt (um acumulador double perde centavo
 * em cancelamento: [[1, 90071992547409.9], [1, 0.03], [1, 0, 90071992547409.9]] somava 2 — Codex F1). Uma linha
 * ilegível → NaN (nunca soma parcial); total fora do inteiro seguro → NaN.
 */
export function somaDasLinhasEmCentavos<T>(
  itens: ReadonlyArray<T>,
  linha: (item: T) => readonly [number, number] | readonly [number, number, number],
): number {
  let total = 0n;
  for (const item of itens) {
    const [quantidade, unitario, desconto = 0] = linha(item);
    const c = linhaEmCentavos(quantidade, unitario, desconto);
    if (c === null) return Number.NaN;
    total += c;
  }
  return centavosSeguros(total);
}

/**
 * Centavos inteiros → reais, só quando o double de `c / 100` lê de volta os MESMOS centavos pelo decimal exato (o
 * texto que o JSON leva ao Postgres); senão NaN. Perto do inteiro seguro a divisão já erra: 8999999090000001 / 100
 * serializa 89999990900000,02 (Codex, fatia dos escritores). Soma fora do inteiro seguro → NaN.
 */
export function reaisDosCentavos(c: number): number {
  if (!Number.isSafeInteger(c)) return Number.NaN;
  const reais = c / 100;
  return centavosDoValor(reais) === c ? reais : Number.NaN;
}
/**
 * O desconto cabe na linha BRUTA? d ≤ q × u no decimal EXATO, ANTES do arredondamento — o `v_d > v_q * v_u` do SQL. Pela
 * linha arredondada, q=1, u=9,996, d=10 passava (round(−0,004, 2) = 0) e o Omie recebia desconto acima do bruto.
 * Algum operando não finito → null (ilegível, nunca "cabe").
 */
export function descontoCabeNaLinha(quantidade: number, unitario: number, desconto: number): boolean | null {
  const q = decimalExato(quantidade);
  const v = decimalExato(unitario);
  const d = decimalExato(desconto);
  if (!q || !v || !d) return null;
  let m = q.m * v.m;
  const e = q.e + v.e;
  let dm = d.m;
  if (d.e > e) m *= 10n ** BigInt(d.e - e);
  else dm *= 10n ** BigInt(e - d.e);
  return dm <= m;
}
// MIRROR-END centavos-exato
