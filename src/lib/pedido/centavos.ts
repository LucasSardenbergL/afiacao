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
