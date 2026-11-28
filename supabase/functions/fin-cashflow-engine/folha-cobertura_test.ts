// folhaCobertaAte (engine v2.9): cobertura de folha por semana, pelo TAMANHO da folha do mês.
// Valores sintéticos. Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/fin-cashflow-engine/
import { igual } from "../_shared/harness-handler_test.ts";
import { FOLHA_FRACAO_MIN, folhaCobertaAte, semanaFolhaCoberta, semanasDescobertasDaJanela, semanasDoBurn, type TituloFolhaCp } from "./folha-cobertura.ts";
import type { RecorrenteFolha } from "./ncg-folha-tributos.ts";

const HOJE = "2026-11-28";
const FIM = "2027-02-28";
const MAPA = [{ omie_codigo: "2.03.01", fluxo_linha: "op_pessoal" }, { omie_codigo: "2.05.01", fluxo_linha: "op_fornecedores" }];
const t = (venc: string, v = 100, cat = "2.03.01"): TituloFolhaCp => ({ valor_documento: v, categoria_codigo: cat, data_vencimento: venc });
/** 6 meses fechados (mai–out) com folha 100 cada: mediana 100. */
const HIST = ["2026-05-05", "2026-06-05", "2026-07-05", "2026-08-05", "2026-09-05", "2026-10-05"].map((d) => t(d));
const base = { hoje: HOJE, horizonteFim: FIM, fonteFolha: true, centralizadaFora: false, cps: HIST, mapa: MAPA, adiantamentoCodigos: [] as string[], recorrentes: [] as RecorrenteFolha[] };
const rodar = (extra: Partial<typeof base>) => folhaCobertaAte({ ...base, ...extra });
const rec = (dia: number, valor = 100, extra: Partial<RecorrenteFolha> = {}): RecorrenteFolha => ({
  valor, tipo: "saida", is_folha: true, dia_do_mes: dia, inicio: "2026-01-01", fim: null, ...extra,
});

Deno.test("controle: nov e dez completos, jan vazio → cobertura até o fim de dezembro", () => {
  igual(rodar({ cps: [...HIST, t("2026-11-05"), t("2026-12-05")] }), "2026-12-31", "ate");
});

Deno.test("o caso de prod: 1 título pequeno por mês depois do 2º mês NÃO cobre", () => {
  igual(rodar({ cps: [...HIST, t("2026-11-05"), t("2026-12-05"), t("2027-01-05", 5), t("2027-02-05", 5)] }), "2026-12-31", "ate");
});

Deno.test("fronteira da fração: exatamente no mínimo cobre, um pouco abaixo não", () => {
  const v = FOLHA_FRACAO_MIN * 100;
  igual(rodar({ cps: [...HIST, t("2026-11-05", v)] }), "2026-11-30", "no mínimo");
  igual(rodar({ cps: [...HIST, t("2026-11-05", v - 1)] }), null, "abaixo");
});

Deno.test("mês corrente incompleto: nada coberto (a corrente começa no mês corrente)", () => {
  igual(rodar({ cps: [...HIST, t("2026-11-05", 10), t("2026-12-05")] }), null, "ate");
});

Deno.test("buraco no meio para a corrente", () => {
  igual(rodar({ cps: [...HIST, t("2026-11-05"), t("2027-01-05")] }), "2026-11-30", "ate");
});

Deno.test("sem fonte da janela: nada coberto", () => {
  igual(rodar({ fonteFolha: false, cps: [...HIST, t("2026-11-05")] }), null, "ate");
});

Deno.test("fora da central de folha: todo o horizonte", () => {
  igual(rodar({ centralizadaFora: true, cps: [] }), FIM, "ate");
});

Deno.test("histórico curto (2 meses com folha): sem referência, nada coberto; 3 meses bastam", () => {
  igual(rodar({ cps: [t("2026-09-05"), t("2026-10-05"), t("2026-11-05")] }), null, "2 meses");
  igual(rodar({ cps: [t("2026-08-05"), t("2026-09-05"), t("2026-10-05"), t("2026-11-05")] }), "2026-11-30", "3 meses");
});

Deno.test("referência é a MEDIANA: um mês de 13º no histórico não sobe a régua", () => {
  const hist = [...HIST.slice(0, 5), t("2026-10-05", 1000)];
  igual(rodar({ cps: [...hist, t("2026-11-05", 70)] }), "2026-11-30", "ate");
});

Deno.test("só código do mapa de pessoal conta; adiantamento e fornecedor não", () => {
  igual(rodar({ cps: [...HIST, t("2026-11-05", 100, "2.05.01")] }), null, "fornecedor");
  igual(rodar({ cps: [...HIST, t("2026-11-05")], adiantamentoCodigos: ["2.03.01"] }), null, "adiantamento");
});

Deno.test("recorrente de folha soma ao mês e cobre; recorrente de entrada ou não-folha não", () => {
  igual(rodar({ cps: [], recorrentes: [rec(5)] }), FIM, "recorrente sem fim");
  igual(rodar({ cps: [], recorrentes: [rec(5, 100, { is_folha: false }), rec(5, 100, { tipo: "entrada" })] }), null, "não-folha");
});

Deno.test("semanaFolhaCoberta: fim no limite é coberta, um dia depois não; null nunca", () => {
  igual(semanaFolhaCoberta("2026-12-31", "2026-12-31"), true, "limite");
  igual(semanaFolhaCoberta("2027-01-01", "2026-12-31"), false, "depois");
  igual(semanaFolhaCoberta("2026-12-01", null), false, "null");
});

Deno.test("v2.10: valor nulo tira o mês da referência (não baixa a régua); no horizonte só descobre", () => {
  // Controle: com set/2026 = 100 conhecido, a mediana é 100 e nov = 70 cobre.
  igual(rodar({ cps: [...HIST, t("2026-11-05", 70)] }), "2026-11-30", "controle");
  // Ref com 4 meses de 20 + 2 de 100: mediana 20 → nov = 70 cobriria. Com os 4 de 20 tendo um título de valor
  // DESCONHECIDO cada, eles saem da referência (sobram 2 < 3): nada coberto, em vez de cobrir com a régua baixa.
  const nulo = (d: string): TituloFolhaCp => ({ valor_documento: null, categoria_codigo: "2.03.01", data_vencimento: d });
  const baixos = ["2026-05-05", "2026-06-05", "2026-07-05", "2026-08-05"];
  const hist = [...baixos.map((d) => t(d, 20)), t("2026-09-05"), t("2026-10-05")];
  igual(rodar({ cps: [...hist, t("2026-11-05", 70)] }), "2026-11-30", "régua baixa cobre (controle do controle)");
  igual(rodar({ cps: [...hist, ...baixos.map(nulo), t("2026-11-05", 70)] }), null, "meses com valor desconhecido fora da referência");
  // No horizonte: o nulo não soma (piso) — nov só com o nulo não cobre.
  igual(rodar({ cps: [...HIST, nulo("2026-11-05")] }), null, "nulo no mês corrente não cobre");
  igual(rodar({ cps: [...HIST, { valor_documento: Number.NaN, categoria_codigo: "2.03.01", data_vencimento: "2026-05-06" }, t("2026-11-05", 70)] }), "2026-11-30", "NaN tira só maio (sobram 5)");
});

Deno.test("v2.10: burn pelas semanas cobertas; nenhuma coberta → todas", () => {
  const s = (inicio: string, folha_coberta?: boolean) => ({ inicio, folha_coberta });
  const sem = [s("a", true), s("b", true), s("c", false), s("d")];
  igual(semanasDoBurn(sem).map((x) => x.inicio), ["a", "b"], "só cobertas");
  igual(semanasDoBurn([s("c", false), s("d")]).map((x) => x.inicio), ["c", "d"], "nenhuma coberta");
  igual(semanasDoBurn([]).length, 0, "vazio");
});

Deno.test("v2.10: semanas descobertas da janela do caixa_negativo (só a janela; undefined não atesta)", () => {
  const s = (inicio: string, folha_coberta?: boolean) => ({ inicio, folha_coberta });
  const sem = [s("a", true), s("b", true), s("c", false), s("d"), s("e", false)];
  igual(semanasDescobertasDaJanela(sem, 2).length, 0, "janela coberta");
  igual(semanasDescobertasDaJanela(sem, 4).map((x) => x.inicio), ["c", "d"], "fronteira da janela");
});
