// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import {
  conferirImposto, dozeMesesAntes, lerAnteriores, lancadoNosMesesAnteriores, montarConferenciaImposto, motivoConferenciaImposto, periodoDaGuia, receitaDaBase,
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
    if (Number.isNaN(c.esperado) || Number.isNaN(c.lancado)) throw new Error("NaN no contrato");
  }
  eq(C({ esperado: 0, lancado: 0 }).situacao, "sem_imposto_esperado");
});
Deno.test("imposto lançado sem receita no período avisa em reais, sem delta", () => {
  const c = C({ esperado: 0, lancado: 5000 });
  eq([c.situacao, c.delta_pct], ["nao_esperado", null]);
  if (!motivoConferenciaImposto(c, "caixa")!.includes("R$ 5000.00 pago")) throw new Error("texto");
});
Deno.test("limite exato em centavos não vira aviso por ponto flutuante", () => {
  eq([C({ esperado: 2282.28, lancado: 2852.85 }).situacao, C({ esperado: 2293.68, lancado: 1720.26 }).situacao], ["dentro", "dentro"]);
  const q = (mes: number, lancado: number) => C({ regime: "caixa", periodo: periodoDaGuia("presumido", 2026, mes), esperado: 2293.68, lancado }).situacao;
  eq([q(4, 573.42), q(5, 1146.84), q(4, 573.41)], ["em_quotas", "em_quotas", "abaixo"]);
});

// ── montagem a partir dos snapshots ──
type M = Parameters<typeof montarConferenciaImposto>[0];
const historico = Array.from({ length: 36 }, (_, i) => ({ ano: 2024 + Math.floor(i / 12), mes: (i % 12) + 1, receita_bruta: 100 + i }));
const rec = (ano: number, mes: number) => 100 + (ano - 2024) * 12 + mes - 1;
const Mt = (p: Partial<M> = {}) => montarConferenciaImposto({
  regime: "competencia", ano: 2026, mes: 5, regimeVigente: () => "presumido", historico, impostosDoMes: {}, anteriores: [],
  esperadoSimples: (rbt12, r) => rbt12 + r / 1000, esperadoPresumido: (r) => r, mesEncerrado: true, ...p,
});
Deno.test("montagem presumido: base do trimestre anterior, soma abril e maio, ignora PIS", () => {
  const c = Mt({ anteriores: [{ mes: 4, impostos: { irpj: 200, ded_pis: 9999 } }], impostosDoMes: { csll: 100, ded_cofins: 9999 } });
  eq([c.periodo, c.esperado, c.lancado], ["1º trimestre de 2026", rec(2026, 1) + rec(2026, 2) + rec(2026, 3), 300]);
});
Deno.test("montagem: leitura dos anteriores falhou é sem_base, nunca 'nada lançado'", () => {
  const c = Mt({ anteriores: null });
  eq([c.situacao, c.lancado, motivoConferenciaImposto(c, "competencia")], ["sem_base", null, null]);
  eq(Mt({ mes: 4, anteriores: null }).lancado, 0, "abril não depende de meses anteriores");
});
Deno.test("montagem simples: receita do mês anterior e RBT12 dos 12 meses antes dela", () => {
  const c = Mt({ mes: 1, regimeVigente: () => "simples", impostosDoMes: { das: 7 } });
  let rbt = 0;
  for (let m = 1; m <= 11; m++) rbt += rec(2025, m);
  rbt += rec(2024, 12);
  eq([c.periodo, c.esperado, c.lancado], ["12/2025", Math.round((rbt + rec(2025, 12) / 1000) * 100) / 100, 7]);
});
Deno.test("montagem simples: RBT12 incompleto ou com mês nulo é sem_base", () => {
  const s = { mes: 1, regimeVigente: () => "simples" as const, impostosDoMes: { das: 7 } };
  eq(Mt({ ...s, historico: historico.filter((h) => !(h.ano === 2025 && h.mes === 3)) }).situacao, "sem_base");
  eq(Mt({ ...s, historico: historico.map((h) => h.ano === 2025 && h.mes === 3 ? { ...h, receita_bruta: null } : h) }).situacao, "sem_base");
});
Deno.test("montagem: troca de regime no meio (colacor jan/2023) não cobra IRPJ de trimestre do Simples", () => {
  const virada = (a: number, _m: number) => a >= 2026 ? "presumido" as const : "simples" as const;
  eq([1, 2, 3].map((mes) => Mt({ mes, regimeVigente: virada, anteriores: [{ mes: 1, impostos: {} }, { mes: 2, impostos: {} }] }).situacao), ["sem_base", "sem_base", "sem_base"]);
  eq(Mt({ mes: 4, regimeVigente: virada }).situacao, "nada_lancado");
});
Deno.test("leitura auxiliar fora do formato LANÇA; vazia é válida", () => {
  eq(lerAnteriores([]), []);
  eq(lerAnteriores([{ mes: 4, impostos: null }]).length, 1);
  for (const ruim of [{}, null, [null], [{ impostos: {} }]]) {
    let erro = "";
    try { lerAnteriores(ruim); } catch (e) { erro = (e as Error).message; }
    eq(erro, "snapshots anteriores fora do formato");
  }
});
Deno.test("RBT12 no limite exato da faixa: soma em centavos, sem 3600000.000000001", () => {
  const meses = dozeMesesAntes({ ano: 2026, mes: 1 });
  eq([meses[0], meses[11]], [{ ano: 2025, mes: 12 }, { ano: 2025, mes: 1 }]);
  const h = meses.map((m, i) => ({ ...m, receita_bruta: i === 11 ? 299999.67 : 300000.03 }));
  eq(receitaDaBase(h, meses), 3600000);
});
Deno.test("estorno maior que o lançado não é descrito como 'nenhum imposto'", () => {
  const m = motivoConferenciaImposto(C({ lancado: -200 }), "competencia")!;
  if (!m.includes("saldo negativo de R$ 200.00") || m.includes("Nenhum")) throw new Error(m);
});
