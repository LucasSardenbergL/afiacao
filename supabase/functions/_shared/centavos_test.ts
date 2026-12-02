// Roda: deno test supabase/functions/_shared/centavos_test.ts
import { centavos } from "./centavos.ts";

function eq(a: unknown, b: unknown, msg: string) {
  if (!Object.is(a, b)) throw new Error(`${msg}: esperado ${String(b)}, veio ${String(a)}`);
}

Deno.test("centavos: half-up na 2ª casa por texto decimal", () => {
  eq(centavos(1.005), 101, "1,005 → 101 (Math.round daria 100)");
  eq(centavos(47.1825), 4718, "0,135 × 349,50");
  eq(centavos(30.85425), 3085, "0,135 × 228,55");
  eq(centavos(0), 0, "zero");
  eq(centavos(-1.005), -101, "negativo simétrico");
  eq(centavos(2.675), 268, "2,675 → 268 (toFixed(2) daria 2,67)");
});

Deno.test("centavos: não-finito vira NaN — nunca um número fabricado", () => {
  eq(Number.isNaN(centavos(Number.NaN)), true, "NaN");
  eq(Number.isNaN(centavos(Number.POSITIVE_INFINITY)), true, "Infinity");
});
