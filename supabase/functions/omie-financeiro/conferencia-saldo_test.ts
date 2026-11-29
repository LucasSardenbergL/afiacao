// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import { lerSaldosExtrato, mesesDoCorpo, mesesFechadosRecentes, planoDeLeitura } from "./conferencia-saldo.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

/** Exige RangeError com o trecho da mensagem (a marca do ramo), não "lançou algo". */
function assertRange(fn: () => unknown, trecho: string) {
  try {
    fn();
  } catch (e) {
    if (!(e instanceof RangeError)) throw new Error(`lançou outra coisa: ${String(e)}`);
    if (!e.message.includes(trecho)) throw new Error(`mensagem errada: ${e.message}`);
    return;
  }
  throw new Error(`não lançou (esperado: ${trecho})`);
}

Deno.test("meses fechados recentes: antes do mês de hoje, atravessando o ano", () => {
  assertEquals(mesesFechadosRecentes("2026-11-28", 3), [{ ano: 2026, mes: 8 }, { ano: 2026, mes: 9 }, { ano: 2026, mes: 10 }]);
  assertEquals(mesesFechadosRecentes("2027-01-02", 2), [{ ano: 2026, mes: 11 }, { ano: 2026, mes: 12 }]);
  assertRange(() => mesesFechadosRecentes("28/11/2026", 3), "data inválida");
  assertRange(() => mesesFechadosRecentes("2026-11-28", 0), "n inválido");
});

Deno.test("plano: 1º do mês e 1º do seguinte, sem repetir a fronteira comum", () => {
  const p = planoDeLeitura([{ ano: 2026, mes: 9 }, { ano: 2026, mes: 10 }], "2026-11-28");
  assertEquals(p.datas, ["2026-09-01", "2026-10-01", "2026-11-01"]);
  assertEquals(p.abertos, []);
});

Deno.test("plano: dezembro lê 1º de janeiro do ano seguinte", () => {
  assertEquals(planoDeLeitura([{ ano: 2026, mes: 12 }], "2027-01-01").datas, ["2026-12-01", "2027-01-01"]);
});

Deno.test("plano: mês aberto não é lido (o último dia ainda pode mexer)", () => {
  const p = planoDeLeitura([{ ano: 2026, mes: 10 }, { ano: 2026, mes: 11 }], "2026-11-30");
  assertEquals(p.datas, ["2026-10-01", "2026-11-01"]);
  assertEquals(p.abertos, [{ ano: 2026, mes: 11 }]);
  // no próprio dia 1º do mês seguinte o mês anterior já fechou
  assertEquals(planoDeLeitura([{ ano: 2026, mes: 11 }], "2026-12-01").fechados, [{ ano: 2026, mes: 11 }]);
});

Deno.test("plano: mês malformado LANÇA (não vira 'nada a ler')", () => {
  assertRange(() => planoDeLeitura([{ ano: 2026, mes: 13 }], "2026-11-28"), "mês inválido");
  assertRange(() => planoDeLeitura([{ ano: 2026.5, mes: 1 }], "2026-11-28"), "mês inválido");
  assertRange(() => planoDeLeitura([], "2026-11-28"), "de 1 a 24 meses");
});

Deno.test("saldos: nSaldoAnterior numérico é o que grava; os outros vêm crus", () => {
  assertEquals(
    lerSaldosExtrato({ nSaldoAnterior: 555586.81, nSaldoAnteriorPrevisto: 1, nSaldoAtual: 2, nSaldoConciliado: "x" }),
    { saldo_anterior: 555586.81, saldo_anterior_previsto: 1, saldo_atual: 2, saldo_conciliado: null },
  );
  assertEquals(lerSaldosExtrato({ nSaldoAnterior: 0 })?.saldo_anterior, 0, "0 medido é fato");
});

Deno.test("saldos: ausente ≠ zero — sem nSaldoAnterior numérico não grava", () => {
  assertEquals(lerSaldosExtrato(null), null);
  assertEquals(lerSaldosExtrato([]), null);
  assertEquals(lerSaldosExtrato({ nSaldoAtual: 10 }), null);
  assertEquals(lerSaldosExtrato({ nSaldoAnterior: "10" }), null);
  assertEquals(lerSaldosExtrato({ nSaldoAnterior: Number.NaN }), null);
});

Deno.test("corpo: sem ano/meses = 3 fechados; parcial ou malformado LANÇA", () => {
  assertEquals(mesesDoCorpo(undefined, undefined, "2026-11-28").length, 3);
  assertEquals(mesesDoCorpo(2026, [9, 10], "2026-11-28"), [{ ano: 2026, mes: 9 }, { ano: 2026, mes: 10 }]);
  assertRange(() => mesesDoCorpo(2026, undefined, "2026-11-28"), "informe `ano`");
  assertRange(() => mesesDoCorpo("2026", [9], "2026-11-28"), "informe `ano`");
  assertRange(() => mesesDoCorpo(2026, ["9"], "2026-11-28"), "informe `ano`");
});
