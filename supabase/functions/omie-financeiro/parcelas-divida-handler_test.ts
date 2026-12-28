// Principal × juros da parcela de empréstimo pelo HANDLER real (calcular_dre), com PostgREST falso.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness();
await import(new URL("./index.ts", import.meta.url).href);
const handler = h.handler();

type Linha = Record<string, unknown>;
const baixa = (o: Linha = {}): Linha => ({
  id: "b-1", omie_codigo_lancamento: 11, omie_ncodbaixa: 501, data_movimento: "2026-03-28", valor: 1000, ausente_omie_desde: null, ...o,
});
const PARCELA: Linha = { id: "p-1", divida_id: "d-1", data_vencimento: "2026-03-28", valor_amortizacao: 800, valor_juros: 200, valor_total: 1000, estimado: false };
const titulo = (o: Linha = {}): Linha => ({
  id: "cp-1", omie_codigo_lancamento: 11, valor_documento: 1000, valor_pago: 0, data_pagamento: null, data_vencimento: "2026-03-28",
  data_emissao: "2026-03-01", omie_codigo_cliente_fornecedor: 5, categoria_codigo: "2.05.03", categoria_descricao: "Pagamento de Empréstimos", status_titulo: "PAGO", ...o,
});

function banco(o: { dividas?: Linha[]; parcelas?: Linha[]; titulos?: Linha[]; baixas?: Linha[]; liquido?: number; falha?: string } = {}) {
  const dre = new Map<string, Linha>();
  const leituras: string[] = [];
  h.responderForaDoGate(async (r) => {
    const url = new URL(r.url);
    const tabela = url.pathname.replace("/rest/v1/", "");
    const objeto = (r.headers.get("Accept") ?? "").includes("vnd.pgrst.object");
    // Devolve só as colunas pedidas, como o PostgREST: coluna fora do `select` não pode "funcionar" aqui.
    const colunas = url.searchParams.get("select")?.split(",").map((c) => c.trim());
    const recortar = (v: unknown) =>
      Array.isArray(v) && colunas && !colunas.includes("*")
        ? v.map((l) => Object.fromEntries(Object.entries(l as Linha).filter(([k]) => colunas.includes(k))))
        : v;
    const json = (v: unknown, status = 200) => new Response(JSON.stringify(r.method === "GET" ? recortar(v) : v), { status, headers: { "content-type": "application/json" } });
    if (r.method === "GET") {
      leituras.push(`${tabela}?${url.searchParams}`);
      if (tabela === o.falha) return json({ code: "57014", message: "timeout" }, 500);
      if (url.searchParams.get("id")?.startsWith("gt.")) return json([]);
      if (tabela === "fin_dividas") return json(o.dividas ?? [{ id: "d-1", cp_inclusion_status: "nao_sei" }]);
      if (tabela === "fin_ic_contrapartes") return json([{ omie_codigo_cliente: 77 }]);
      if (tabela === "company_cnpjs") return json([{ company: "oben", cnpj_normalized: "1" }, { company: "colacor", cnpj_normalized: "2" }]);
      if (tabela === "omie_customer_account_map") {
        return json(url.searchParams.get("evidence_document_normalized") === "in.(2)" ? [{ omie_codigo_cliente: 88 }] : []);
      }
      if (tabela === "fin_movimentacoes" && url.searchParams.get("categoria_descricao") === "eq.CONTA_CORRENTE_PAG") {
        return json(o.baixas ?? [baixa()]);
      }
      // Ótica do título conciliada com as baixas: é o que faz o plano de caixa recompor o valor de FACE.
      if (tabela === "fin_movimentacoes" && url.searchParams.get("categoria_descricao") === "eq.CONTA_A_PAGAR") {
        const liquido = o.liquido ?? (o.baixas ?? [baixa()]).reduce((s, x) => s + Number(x.valor), 0);
        return json([{ id: "o-1", omie_codigo_lancamento: 11, resumo_val_liquido: liquido, resumo_liquidado: true, resumo_lido_em: "2026-03-29T00:00:00Z" }]);
      }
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

const PENDENTES_CAIXA: Array<[string, Parameters<typeof banco>[0], string]> = [
  ["duas baixas com desconto (500 + 450)", { baixas: [baixa({ valor: 500 }), baixa({ id: "b-2", omie_ncodbaixa: 502, valor: 450 })] }, "baixa_nao_confere"],
  ["baixa com mora (1.015)", { baixas: [baixa({ valor: 1015 })] }, "baixa_nao_confere"],
  ["parcial que soma quase o total", { titulos: [titulo({ status_titulo: "PAGTO PARCIAL", valor_pago: 999.99 })] }, "baixa_nao_confere"],
  ["mora numa baixa sem identidade (líquido 1.015)", { liquido: 1015 }, "baixa_nao_confere"],
  ["falta baixa bancária (500 de 1.000 liquidados)", { baixas: [baixa({ valor: 500 })], liquido: 1000 }, "baixa_nao_confere"],
  ["pago sem baixa bancária", { baixas: [] }, "baixa_nao_confere"],
];
for (const [caso, dados, motivo] of PENDENTES_CAIXA) {
  Deno.test(`handler caixa: ${caso} não é aberto`, async () => {
    const b = banco(dados);
    igual(await calcular("caixa"), 200, "status");
    const l = b.dre.get("caixa");
    igual([l?.despesas_financeiras, l?.resultado_provisorio], [0, true], "resultado");
    igual((det(l).parcelas_divida as Linha).pendentes, { [motivo]: 1 }, "motivo");
  });
}

const PENDENTES_COMPETENCIA: Array<[string, Parameters<typeof banco>[0], string]> = [
  ["título ausente do Omie", { titulos: [titulo({ ausente_omie_desde: "2026-04-01" })] }, "titulo_ausente_no_omie"],
  ["fornecedor é empresa do grupo", { titulos: [titulo({ omie_codigo_cliente_fornecedor: 77 })] }, "emprestimo_entre_empresas"],
  ["empresa do grupo só no mapa por documento", { titulos: [titulo({ omie_codigo_cliente_fornecedor: 88 })] }, "emprestimo_entre_empresas"],
  ["fornecedor sem código", { titulos: [titulo({ omie_codigo_cliente_fornecedor: null })] }, "fornecedor_desconhecido"],
  ["dívida declarada fora do contas a pagar", { dividas: [{ id: "d-1", cp_inclusion_status: "nao" }] }, "divida_fora_do_cp"],
];
for (const [caso, dados, motivo] of PENDENTES_COMPETENCIA) {
  Deno.test(`handler competencia: ${caso} não é aberto`, async () => {
    const b = banco(dados);
    igual(await calcular("competencia"), 200, "status");
    const l = b.dre.get("competencia");
    igual(resumo(l), [0, 0, 1000, true], "resultado");
    igual((det(l).parcelas_divida as Linha).pendentes, { [motivo]: 1 }, "motivo");
  });
}

for (const falha of ["fin_dividas", "fin_divida_parcelas", "fin_ic_contrapartes", "company_cnpjs", "omie_customer_account_map"]) {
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
