import { igual as conferir } from "../_shared/harness-handler_test.ts";
import {
  type Abertura,
  abrirParcelas,
  centavos,
  novoResumoParcelasDivida,
  type ParcelaCadastrada,
  separarValorDoMes,
  type TituloEmprestimo,
} from "./parcelas-divida.ts";

const igual = (a: unknown, b: unknown, msg = "valor") => conferir(a, b, msg);

const P = (o: Partial<ParcelaCadastrada> = {}): ParcelaCadastrada => ({
  vencimento: "2026-03-28", amortizacaoCent: 80_000, jurosCent: 20_000, totalCent: 100_000, estimada: false, ...o,
});
const T = (o: Partial<TituloEmprestimo> = {}): TituloEmprestimo => ({ codigo: 1, vencimento: "2026-03-28", valorCent: 100_000, ...o });
const motivo = (a: Abertura | undefined) => (a?.tipo === "pendente" ? a.motivo : a?.tipo);

Deno.test("casamento único separa principal e juros", () => {
  igual(abrirParcelas([T()], [P()]).get(1), { tipo: "separar", principalCent: 80_000, jurosCent: 20_000, totalCent: 100_000 });
});

Deno.test("vencimento: 7 dias de diferença casam, 8 não", () => {
  igual(motivo(abrirParcelas([T({ vencimento: "2026-04-04" })], [P()]).get(1)), "separar");
  igual(motivo(abrirParcelas([T({ vencimento: "2026-04-05" })], [P()]).get(1)), "sem_parcela_cadastrada");
});

Deno.test("um centavo de diferença no valor não casa", () => {
  igual(motivo(abrirParcelas([T({ valorCent: 100_001 })], [P()]).get(1)), "sem_parcela_cadastrada");
});

Deno.test("parcela fixa mensal: cada título casa com o seu mês", () => {
  const meses = ["2026-01-28", "2026-02-28", "2026-03-28"];
  const r = abrirParcelas(
    meses.map((vencimento, i) => T({ codigo: i + 1, vencimento })),
    meses.map((vencimento, i) => P({ vencimento, jurosCent: 20_000 - i, amortizacaoCent: 80_000 + i })),
  );
  igual([1, 2, 3].map((c) => { const a = r.get(c); return a?.tipo === "separar" ? a.jurosCent : null; }), [20_000, 19_999, 19_998]);
});

Deno.test("dois títulos para uma parcela: nenhum dos dois separa", () => {
  const r = abrirParcelas([T(), T({ codigo: 2, vencimento: "2026-04-01" })], [P()]);
  igual([motivo(r.get(1)), motivo(r.get(2))], ["casamento_ambiguo", "casamento_ambiguo"]);
});

Deno.test("duas parcelas para um título: não separa, mesmo que uma seja estimada", () => {
  igual(motivo(abrirParcelas([T()], [P(), P({ estimada: true })]).get(1)), "casamento_ambiguo");
});

Deno.test("estimada e soma que não fecha seguem pendentes", () => {
  igual(motivo(abrirParcelas([T()], [P({ estimada: true })]).get(1)), "parcela_estimada");
  igual(motivo(abrirParcelas([T()], [P({ jurosCent: 0 })]).get(1)), "soma_nao_fecha");
  igual(motivo(abrirParcelas([T()], [P({ amortizacaoCent: 100_000 })]).get(1)), "soma_nao_fecha");
});

Deno.test("empréstimo sem juros: principal inteiro é uma resposta válida", () => {
  igual(motivo(abrirParcelas([T()], [P({ amortizacaoCent: 100_000, jurosCent: 0 })]).get(1)), "separar");
});

Deno.test("valor do mês diferente da parcela não é rateado", () => {
  const a: Abertura = { tipo: "separar", principalCent: 80_000, jurosCent: 20_000, totalCent: 100_000 };
  const r = novoResumoParcelasDivida();
  igual(separarValorDoMes(a, 500, r), null);
  igual(separarValorDoMes(a, 1010, r), null);
  igual(separarValorDoMes(undefined, 1000, r), null);
  igual(separarValorDoMes(a, 1000, r), { principal: 800, juros: 200 });
  igual(r, {
    contrato: "parcelas-divida-v1", separadas: 1, principal: 800, juros: 200,
    pendentes: { valor_do_mes_difere: 2, sem_parcela_cadastrada: 1 },
  });
});

Deno.test("centavos: ausente ou ilegível é null, nunca zero", () => {
  igual([null, undefined, "", "abc", 0, "18779.49"].map(centavos), [null, null, null, null, 0, 1_877_949]);
});
