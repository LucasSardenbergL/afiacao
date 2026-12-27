// Principal × juros da parcela de empréstimo pelo HANDLER real (calcular_dre), com PostgREST falso.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness();
await import(new URL("./index.ts", import.meta.url).href);
const handler = h.handler();

type Linha = Record<string, unknown>;
const PARCELA: Linha = { id: "p-1", data_vencimento: "2026-03-28", valor_amortizacao: 800, valor_juros: 200, valor_total: 1000, estimado: false };
const titulo = (o: Linha = {}): Linha => ({
  id: "cp-1", omie_codigo_lancamento: 11, valor_documento: 1000, valor_pago: 0, data_pagamento: null, data_vencimento: "2026-03-28",
  categoria_codigo: "2.05.03", categoria_descricao: "Pagamento de Empréstimos", status_titulo: "PAGO", ...o,
});

function banco(o: { dividas?: Linha[]; parcelas?: Linha[]; titulos?: Linha[]; falha?: string } = {}) {
  const dre = new Map<string, Linha>();
  const leituras: string[] = [];
  h.responderForaDoGate(async (r) => {
    const url = new URL(r.url);
    const tabela = url.pathname.replace("/rest/v1/", "");
    const objeto = (r.headers.get("Accept") ?? "").includes("vnd.pgrst.object");
    const json = (v: unknown, status = 200) => new Response(JSON.stringify(v), { status, headers: { "content-type": "application/json" } });
    if (r.method === "GET") {
      leituras.push(`${tabela}?${url.searchParams}`);
      if (tabela === o.falha) return json({ code: "57014", message: "timeout" }, 500);
      if (url.searchParams.get("id")?.startsWith("gt.")) return json([]);
      if (tabela === "fin_dividas") return json(o.dividas ?? [{ id: "d-1", company: "oben" }]);
      if (tabela === "fin_divida_parcelas") return json(o.parcelas ?? [PARCELA]);
      if (tabela === "fin_contas_pagar") {
        const cat = url.searchParams.get("categoria_codigo");
        return json((o.titulos ?? [titulo()]).filter((t) => !cat || cat.includes(String(t.categoria_codigo))));
      }
      if (tabela === "fin_categoria_dre_mapping") {
        return json(["2.05.03", "2.06.94"].map((omie_codigo) => ({ omie_codigo, dre_linha: "fora_dre", company: "oben" })));
      }
      if (tabela === "fin_config_cashflow") return json(objeto ? { dre_tributario: null } : []);
      return json([]);
    }
    if (tabela === "rpc/fin_mes_travado_por") return json(null);
    if (/^rpc\/fin_titulo_baixas_c[rp]_mapa$/.test(tabela)) return json({ total: 0, pares: [] });
    if (tabela === "rpc/fin_cmv_gerencial_mes") {
      return json({ versao: "cmv-gerencial-v1", aplica: true, valor: 1, motivo: null, cobertura: 1, margem_itens: 0.4 });
    }
    if (r.method === "POST" && tabela === "fin_dre_snapshots") {
      const l = [await r.json()].flat()[0] as Linha;
      dre.set(String(l.regime), l);
      return new Response(null, { status: 201 });
    }
    if (r.method === "POST" && tabela === "fin_sync_log") return json(objeto ? { id: "log-1" } : [{ id: "log-1" }], 201);
    return json(objeto ? null : []);
  });
  return { dre, leituras };
}

async function calcular(regime: "competencia" | "caixa") {
  const r = await handler(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/omie-financeiro`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
    body: JSON.stringify({ action: "calcular_dre", company: "oben", ano: 2026, meses: [3], regime }),
  }));
  await r.body?.cancel();
  return r.status;
}
const resumo = (l: Linha | undefined) => [l?.despesas_financeiras, l?.resultado_liquido, l?.fora_dre, l?.resultado_provisorio];
const det = (l: Linha | undefined) => l?.detalhamento as Record<string, Linha>;

for (const regime of ["competencia", "caixa"] as const) {
  Deno.test(`handler ${regime}: parcela casada — só os juros são despesa e o mês deixa de ser provisório`, async () => {
    const b = banco();
    igual(await calcular(regime), 200, "status");
    const l = b.dre.get(regime);
    igual(resumo(l), [200, -200, 0, false], "resultado");
    igual((det(l).nao_resultado as Linha).saidas, 800, "principal fora do resultado");
    igual(det(l).despesas["Pagamento de Empréstimos"], 1000, "o desembolso segue inteiro no detalhamento");
    igual(det(l).composicao_despesas["Pagamento de Empréstimos"], { nao_resultado: 800, despesas_financeiras: 200 }, "composição reconcilia");
    igual(det(l).parcelas_divida, { contrato: "parcelas-divida-v1", separadas: 1, principal: 800, juros: 200, pendentes: {} }, "resumo");
  });

  Deno.test(`handler ${regime}: sem cadastro nada muda — parcela inteira fora do DRE, provisório`, async () => {
    const b = banco({ dividas: [] });
    igual(await calcular(regime), 200, "status");
    const l = b.dre.get(regime);
    igual(resumo(l), [0, 0, 1000, true], "resultado");
    igual((det(l).parcelas_divida as Linha).pendentes, { sem_parcela_cadastrada: 1 }, "motivo");
  });
}

Deno.test("handler: uma parcela aberta e outra pendente — juros entram, o mês segue provisório pelo resto", async () => {
  const b = banco({ titulos: [titulo(), titulo({ id: "cp-2", omie_codigo_lancamento: 12, valor_documento: 350 })] });
  igual(await calcular("competencia"), 200, "status");
  igual(resumo(b.dre.get("competencia")), [200, -200, 350, true], "resultado");
});

Deno.test("handler: parcelamento de imposto igual a uma parcela NÃO é aberto", async () => {
  const b = banco({ titulos: [titulo({ categoria_codigo: "2.06.94", categoria_descricao: "Parcelamento Impostos Federais" })] });
  igual(await calcular("competencia"), 200, "status");
  igual(resumo(b.dre.get("competencia")), [0, 0, 1000, true], "resultado");
});

Deno.test("handler: pagamento de valor diferente no caixa não é rateado", async () => {
  const b = banco({ titulos: [titulo({ valor_pago: 1015 })] });
  igual(await calcular("caixa"), 200, "status");
  igual(resumo(b.dre.get("caixa")), [0, 0, 1015, true], "resultado");
  igual((det(b.dre.get("caixa")).parcelas_divida as Linha).pendentes, { valor_do_mes_difere: 1 }, "motivo");
});

for (const falha of ["fin_dividas", "fin_divida_parcelas"]) {
  Deno.test(`handler: falha ao ler ${falha} não grava DRE como se não houvesse cadastro`, async () => {
    const b = banco({ falha });
    igual((await calcular("competencia")) >= 500, true, "status de erro");
    igual(b.dre.size, 0, "nada gravado");
  });
}

Deno.test("handler: só dívida ATIVA da própria empresa é lida", async () => {
  const b = banco();
  await calcular("competencia");
  const q = decodeURIComponent(b.leituras.find((l) => l.startsWith("fin_dividas?")) ?? "");
  igual([q.includes("company=eq.oben"), q.includes("ativo=eq.true")], [true, true], "filtros");
});
