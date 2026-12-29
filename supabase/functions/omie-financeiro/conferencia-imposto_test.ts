// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import {
  conferirImposto, lancadoNosMesesAnteriores, motivoConferenciaImposto, periodoDaGuia, receitaDaBase,
} from "./conferencia-imposto.ts";

function eq(a: unknown, b: unknown, msg = "") {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${msg} esperado ${JSON.stringify(b)}, recebido ${JSON.stringify(a)}`);
}
type P = Parameters<typeof conferirImposto>[0];
const C = (p: Partial<P> = {}) => conferirImposto({
  regimeTrib: "presumido", regime: "competencia", periodo: periodoDaGuia("presumido", 2026, 4),
  esperado: 1000, lancado: 1000, mesEncerrado: true, ...p,
});

Deno.test("presumido: janeiro paga o 4º trimestre do ano ANTERIOR", () => {
  const p = periodoDaGuia("presumido", 2026, 1);
  eq(p, { rotulo: "4º trimestre de 2025", mesesBase: [{ ano: 2025, mes: 10 }, { ano: 2025, mes: 11 }, { ano: 2025, mes: 12 }], mesesAnteriores: [], quota: 1 });
});
Deno.test("presumido: junho acumula abril e maio e paga o 1º trimestre", () => {
  const p = periodoDaGuia("presumido", 2026, 6);
  eq([p.rotulo, p.mesesBase.map((m) => m.mes), p.mesesAnteriores, p.quota], ["1º trimestre de 2026", [1, 2, 3], [4, 5], 3]);
});
Deno.test("presumido: dezembro paga o 3º trimestre", () => {
  const p = periodoDaGuia("presumido", 2026, 12);
  eq([p.rotulo, p.mesesBase.map((m) => m.mes), p.mesesAnteriores], ["3º trimestre de 2026", [7, 8, 9], [10, 11]]);
});
Deno.test("simples: a guia paga o mês anterior e vira o ano", () => {
  eq(periodoDaGuia("simples", 2026, 1).mesesBase, [{ ano: 2025, mes: 12 }]);
  eq(periodoDaGuia("simples", 2026, 11).rotulo, "10/2026");
});
Deno.test("base: falta de UM mês é null, não soma parcial; zero registrado conta", () => {
  const h = [{ ano: 2025, mes: 10, receita_bruta: 10 }, { ano: 2025, mes: 11, receita_bruta: 0 }];
  const m = (mes: number) => ({ ano: 2025, mes });
  eq(receitaDaBase(h, [m(10), m(11)]), 10);
  eq(receitaDaBase(h, [m(10), m(11), m(12)]), null);
  eq(receitaDaBase([{ ano: 2025, mes: 10, receita_bruta: null }], [m(10)]), null);
});
Deno.test("anteriores: soma irpj e csll; mês ausente ou ilegível é null", () => {
  eq(lancadoNosMesesAnteriores([{ mes: 4, impostos: { irpj: 10, csll: 5, ded_pis: 99 } }, { mes: 5, impostos: {} }], [4, 5]), 15);
  eq(lancadoNosMesesAnteriores([{ mes: 4, impostos: { irpj: 10 } }], [4, 5]), null);
  eq(lancadoNosMesesAnteriores([{ mes: 4, impostos: null }], [4]), null);
  eq(lancadoNosMesesAnteriores([{ mes: 4, impostos: { irpj: "10" } }], [4]), null);
});
Deno.test("guia real da Oben de janeiro fica dentro do esperado (antes: +268%)", () => {
  const c = C({ periodo: periodoDaGuia("presumido", 2026, 1), esperado: 15020 + 11351, lancado: 16088.45 + 12242.08 });
  eq(c.situacao, "dentro");
  eq(motivoConferenciaImposto(c, "competencia"), null);
});
Deno.test("nada lançado depois do prazo AVISA (antes: mudo)", () => {
  const c = C({ lancado: 0 });
  eq(c.situacao, "nada_lancado");
  if (!motivoConferenciaImposto(c, "competencia")!.startsWith("Nenhum IRPJ+CSLL lançado para 1º trimestre de 2026")) throw new Error("texto");
});
Deno.test("mês aberto não acusa falta, mas já acusa excesso", () => {
  eq(C({ lancado: 0, mesEncerrado: false }).situacao, "aguardando_prazo");
  eq(C({ lancado: 1300, mesEncerrado: false }).situacao, "acima");
});
Deno.test("limites da tolerância: 25% não avisa, acima disso avisa", () => {
  eq([C({ lancado: 750 }).situacao, C({ lancado: 1250 }).situacao], ["dentro", "dentro"]);
  eq([C({ lancado: 749 }).situacao, C({ lancado: 1251 }).situacao], ["abaixo", "acima"]);
});
Deno.test("caixa: 1ª quota não é falta; na 3ª o total é devido", () => {
  const caixa = (mes: number, lancado: number) => C({ regime: "caixa", periodo: periodoDaGuia("presumido", 2026, mes), lancado });
  eq([caixa(4, 334).situacao, caixa(4, 334).delta_pct], ["em_quotas", null]);
  eq([caixa(4, 200).situacao, caixa(5, 334).situacao, caixa(6, 667).situacao], ["abaixo", "abaixo", "abaixo"]);
  eq(C({ lancado: 334 }).situacao, "abaixo", "competência não parcela");
});
Deno.test("sem base ou sem imposto esperado: nunca vira aviso nem 0", () => {
  for (const c of [C({ esperado: null }), C({ lancado: null }), C({ esperado: NaN })]) {
    eq([c.situacao, c.delta_pct, motivoConferenciaImposto(c, "caixa")], ["sem_base", null, null]);
  }
  eq(C({ esperado: 0, lancado: 0 }).situacao, "sem_imposto_esperado");
});
