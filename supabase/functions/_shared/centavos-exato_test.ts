// deno test --no-remote supabase/functions/_shared/centavos-exato_test.ts
//
// O dono único do total da linha (bloco `centavos-exato`, Onda 3): cada caso abaixo é um P0 das rodadas do Codex
// (#4164 r1–r5 e o desenho da Onda 3) ou uma fronteira do `round(numeric, 2)` do Postgres. O número esperado é o que o
// Postgres dá sobre os decimais exatos — `db/test-centavos-paridade.sh` prova o mesmo executando o SQL.

import { centavosDaLinhaExata, centavosDoValor, reaisDosCentavos, somaDasLinhasEmCentavos } from "./centavos-exato.ts";

// O caminho que a fatia dos escritores (2026-12-04) aposentou — `_shared/centavos.ts`, `toFixed(9)` sobre o double —,
// reproduzido aqui só como CONTRASTE: prova que os casos abaixo exercitam a diferença.
function centavos(x: number): number {
  if (!Number.isFinite(x)) return Number.NaN;
  if (x < 0) return -centavos(-x);
  const [inteiro, frac] = x.toFixed(9).split(".");
  return Number(inteiro) * 100 + Number(frac.slice(0, 2)) + (Number(frac[2]) >= 5 ? 1 : 0);
}

function eq(a: unknown, b: unknown, msg: string) {
  if (!Object.is(a, b)) throw new Error(`${msg}: esperado ${String(b)}, veio ${String(a)}`);
}

const LINHAS: ReadonlyArray<readonly [number, number, number, number, string]> = [
  [1.0229, 1.080262, 0, 110, "1,1049999998 → 1,10 (o toFixed(9) arredondava duas vezes para 1,11)"],
  [1.5, 2.01, 0, 302, "3,015 → 3,02 (q·v em float vira 3,0149999999999997)"],
  [3, 10.075, 0, 3023, "30,225 → 30,23 (OS da rodada 5)"],
  [1, 1.005, 0, 101, "1,005 → 1,01 (Math.round(100,49999…) daria 1,00)"],
  [1.003, 1.6999, 0, 170, "1,7049997 → 1,70 (a cópia de 6 casas do priceGuard dá 1,71)"],
  [1.0036, 1.111, 0, 111, "1,1149996 → 1,11 (r2: arredondamento duplo)"],
  [100, 7.1249, 0, 71249, "712,49 (r3: PV do ERP)"],
  [1000, 0.104, 0, 10400, "104,00 (r5: Régua)"],
  [0.4999999, 10.01, 0, 500, "5,004998999 → 5,00 (quantidade de 7 casas)"],
  [0.5, 2.01, 0.01, 100, "1,005 − 0,01 = 0,995 → 1,00 (linha líquida com desconto)"],
  [1, 0.005, 0.01, -1, "−0,005 → −0,01: meio centavo para LONGE do zero"],
  [2, 50, 100, 0, "linha integralmente descontada vale 0,00 efetivos"],
  [1e-7, 1, 0, 0, "notação exponencial no String(x)"],
  [0, 123.45, 0, 0, "quantidade zero"],
];

Deno.test("centavosDaLinhaExata: os P0 do Codex e as fronteiras do round(numeric,2)", () => {
  for (const [q, v, d, esperado, porque] of LINHAS) {
    eq(centavosDaLinhaExata(q, v, d), esperado, `${q} × ${v} − ${d} (${porque})`);
  }
});

Deno.test("centavosDaLinhaExata: o par (q, v) separado ≠ centavos(q * v) — por isso a API não aceita o produto", () => {
  eq(centavosDaLinhaExata(1.0229, 1.080262), 110, "exato");
  eq(centavos(1.0229 * 1.080262), 111, "o caminho antigo diverge neste caso (prova de que o caso exercita algo)");
});

Deno.test("ausente ≠ zero: operando não finito ou fora do inteiro seguro → NaN, nunca 0", () => {
  eq(centavosDaLinhaExata(Number.NaN, 1), Number.NaN, "q NaN");
  eq(centavosDaLinhaExata(1, Number.POSITIVE_INFINITY), Number.NaN, "v Infinity");
  eq(centavosDaLinhaExata(1, 1, Number.NaN), Number.NaN, "desconto NaN");
  eq(centavosDaLinhaExata(undefined as unknown as number, 1), Number.NaN, "q undefined");
  eq(centavosDaLinhaExata("2" as unknown as number, 1), Number.NaN, "q string não é número");
  eq(centavosDaLinhaExata(1e15, 100), Number.NaN, "1e17 reais não cabe em centavos seguros");
});

Deno.test("centavosDoValor: um valor só, pelo decimal exato", () => {
  eq(centavosDoValor(1.005), 101, "1,005");
  eq(centavosDoValor(-1.005), -101, "−1,005");
  eq(centavosDoValor(30.22), 3022, "30,22");
  eq(centavosDoValor(-0), 0, "−0");
  eq(centavosDoValor(1e21), Number.NaN, "1e21 fora do inteiro seguro");
  eq(centavosDoValor(Number.NaN), Number.NaN, "NaN");
});

Deno.test("somaDasLinhasEmCentavos: soma das linhas arredondadas; uma ilegível derruba tudo", () => {
  const r3: ReadonlyArray<readonly [number, number]> = [[2, 10.0026], [1, 9.9974]];
  eq(somaDasLinhasEmCentavos(r3, (l) => l), 3001, "r3: 20,01 + 10,00 = 30,01 (crua daria 30,0026; no fim 30,00)");
  const comDesconto: ReadonlyArray<readonly [number, number, number]> = [[0.5, 2.01, 0.01], [0.5, 2.01, 0.01]];
  eq(somaDasLinhasEmCentavos(comDesconto, (l) => l), 200, "duas linhas líquidas de 1,00 (o cupom com round no fim dava 1,99)");
  eq(somaDasLinhasEmCentavos([], (l: readonly [number, number]) => l), 0, "pedido vazio soma 0 (não há linha ausente)");
  eq(somaDasLinhasEmCentavos([[1, 2], [Number.NaN, 1]] as const, (l) => l), Number.NaN, "linha ilegível → NaN, não soma parcial");
});

Deno.test("soma acumula em BigInt: cancelamento não perde centavo (Codex F1, P1)", () => {
  const linhas = [[1, 90071992547409.9, 0], [1, 0.03, 0], [1, 0, 90071992547409.9]] as const;
  eq(somaDasLinhasEmCentavos(linhas, (l) => l), 3, "ordem 1");
  eq(somaDasLinhasEmCentavos([linhas[0], linhas[2], linhas[1]], (l) => l), 3, "ordem 2: a soma não depende da ordem");
});

Deno.test("desconto: omitido vale 0; null explícito é AUSENTE (NaN), como o STRICT do SQL", () => {
  eq(centavosDaLinhaExata(1, 10), 1000, "omitido");
  eq(centavosDaLinhaExata(1, 10, null as unknown as number), Number.NaN, "null explícito");
});

Deno.test("reaisDosCentavos: só devolve reais que o JSON leva sem mudar o centavo", () => {
  eq(reaisDosCentavos(101), 1.01, "1,01");
  eq(reaisDosCentavos(-1), -0.01, "−0,01");
  eq(reaisDosCentavos(209757909), 2097579.09, "R$ 2 mi");
  eq(reaisDosCentavos(8999999090000001), Number.NaN, "c / 100 serializa ,02 (Codex)");
  eq(reaisDosCentavos(Number.MAX_SAFE_INTEGER + 1), Number.NaN, "fora do inteiro seguro");
  eq(reaisDosCentavos(1.5), Number.NaN, "não inteiro");
  eq(reaisDosCentavos(Number.NaN), Number.NaN, "NaN");
});
