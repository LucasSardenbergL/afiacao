// Dono único do total da linha no FRONT — espelho VERBATIM do bloco `centavos-exato` de
// `supabase/functions/_shared/centavos-exato.ts` (Deno não importa de src/). A regra, o porquê e as provas estão no
// cabeçalho de lá; `__tests__/centavos.test.ts` compara o texto dos dois blocos e o comportamento numa grade.
// Mudou aqui, mude lá (o teste fica vermelho antes de os dois divergirem).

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
