// "Depois de fechado, só muda se reabrir" pelo HANDLER real (calcular_dre e calcular_dre_year), com PostgREST falso que
// guarda fechamento, mapa e DRE. O gatilho do banco de verdade é provado em db/test-fin-mes-fechado-resultado.sh.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness();
await import(new URL("./index.ts", import.meta.url).href);
const handler = h.handler();

type Linha = Record<string, unknown>;
/** Uma compra de 600 na categoria 2.01.01, em todo mês. */
const COMPRA: Linha = { id: "cp-1", valor_documento: 600, valor_pago: 0, data_pagamento: null, data_vencimento: "2026-03-20",
  categoria_codigo: "2.01.01", categoria_descricao: "Compra" };

function banco() {
  const b = {
    fechados: new Set<number>(),
    linha: "cmv",
    compras: [COMPRA],
    dre: new Map<string, Linha>(),
    trava: null as null | { status: number; corpo: unknown },
    aoGravar: (_l: Linha) => {},
  };
  h.responderForaDoGate(async (r) => {
    const url = new URL(r.url);
    const tabela = url.pathname.replace("/rest/v1/", "");
    const objeto = (r.headers.get("Accept") ?? "").includes("vnd.pgrst.object");
    const json = (v: unknown, status = 200) => new Response(JSON.stringify(v), { status, headers: { "content-type": "application/json" } });
    if (r.method === "GET") {
      if (tabela === "fin_contas_pagar") return json(url.searchParams.has("id") ? [] : b.compras);
      if (tabela === "fin_categoria_dre_mapping") return json([{ omie_codigo: "2.01.01", dre_linha: b.linha, company: "oben" }]);
      if (tabela === "fin_config_cashflow") return json(objeto ? { dre_tributario: null } : []);
      return json([]);
    }
    if (tabela === "rpc/fin_mes_travado_por") {
      if (b.trava) return json(b.trava.corpo, b.trava.status);
      const { p_mes } = await r.json();
      return json(b.fechados.has(p_mes) ? `2026-0${p_mes}-01` : null);
    }
    if (/^rpc\/fin_titulo_baixas_c[rp]_mapa$/.test(tabela)) return json({ total: 0, pares: [] }); // regime caixa: nenhuma baixa derivada
    if (tabela === "rpc/fin_cmv_gerencial_mes") {
      return json({ versao: "cmv-gerencial-v1", aplica: true, valor: 1, motivo: null, cobertura: 1, margem_itens: 0.4 });
    }
    if (r.method === "POST" && tabela === "fin_dre_snapshots") {
      const l = [await r.json()].flat()[0] as Linha;
      b.aoGravar(l);
      if (b.fechados.has(l.mes as number)) {
        return json({ code: "P0001", message: `DRE_MES_FECHADO: o resultado de 0${l.mes}/2026 da empresa oben está travado pelo fechamento de 2026-0${l.mes}. Reabra o mês para recalcular.` }, 400);
      }
      b.dre.set(`${l.mes}-${l.regime}`, l);
      return new Response(null, { status: 201 });
    }
    if (r.method === "POST" && tabela === "fin_sync_log") return json(objeto ? { id: "log-1" } : [{ id: "log-1" }], 201);
    return json(objeto ? null : []);
  });
  return b;
}

async function chamar(corpo: Linha) {
  const r = await handler(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/omie-financeiro`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
    body: JSON.stringify({ company: "oben", ano: 2026, regime: "competencia", ...corpo }),
  }));
  return { status: r.status, corpo: await r.json() };
}
const pulados = (c: Linha) => (c.meses_pulados as Linha[]).map((p) => `${p.mes}-${p.regime}-${p.motivo}-${p.travado_por}`);

Deno.test("handler: categoria mudou — o mês aberto usa a nova, o fechado fica com o resultado que tinha, o reaberto acompanha", async () => {
  const b = banco();
  await chamar({ action: "calcular_dre", meses: [3, 4] });
  igual([b.dre.get("3-competencia")?.cmv, b.dre.get("4-competencia")?.cmv], [600, 600], "controle: os dois calculados");
  const aprovado = b.dre.get("3-competencia");

  b.fechados.add(3);
  b.linha = "despesas_operacionais";
  const r = await chamar({ action: "calcular_dre", meses: [3, 4] });
  igual(r.status, 200, "fechado não derruba o lote");
  igual(b.dre.get("3-competencia") === aprovado, true, "março fechado não foi regravado");
  igual([b.dre.get("4-competencia")?.cmv, b.dre.get("4-competencia")?.despesas_operacionais], [0, 600], "abril usa a categoria nova");
  igual(pulados(r.corpo), ["3-competencia-mes_fechado-2026-03"], "a resposta diz o que pulou");
  igual((r.corpo.oben as Record<string, Record<string, Linha>>)["3"].competencia.recalculado, false, "e não devolve um DRE no lugar");

  b.fechados.delete(3); // reaberto
  await chamar({ action: "calcular_dre", meses: [3] });
  igual([b.dre.get("3-competencia")?.cmv, b.dre.get("3-competencia")?.despesas_operacionais], [0, 600], "março reaberto recalcula");
});

Deno.test("handler: calcular_dre_year pula o fechado e calcula os outros", async () => {
  const b = banco();
  b.fechados.add(1);
  b.compras = []; // aqui importa quais meses foram gravados, não o valor
  const r = await chamar({ action: "calcular_dre_year", ano: 2025 }); // ano encerrado: 12 meses em qualquer dia
  igual(b.dre.size, 22, "11 meses × 2 regimes");
  igual(pulados(r.corpo).length, 2, "janeiro nos dois regimes");
});

Deno.test("handler: aprovado entre a conferência e a gravação — a recusa do banco vira pulado, não erro 500", async () => {
  const b = banco();
  b.aoGravar = (l) => {
    if (l.mes === 3) b.fechados.add(3);
  };
  const r = await chamar({ action: "calcular_dre", meses: [3, 4] });
  igual([r.status, b.dre.has("3-competencia"), b.dre.has("4-competencia")], [200, false, true], "pula março e segue");
  igual(pulados(r.corpo), ["3-competencia-mes_fechado-2026-03"], "com o motivo");
});

Deno.test("handler: não conseguiu saber se está fechado — falha, não recalcula às cegas", async () => {
  const b = banco();
  b.trava = { status: 404, corpo: { code: "PGRST202", message: "Could not find the function" } };
  const r = await chamar({ action: "calcular_dre", meses: [3] });
  igual([r.status, b.dre.size], [500, 0], "sem a migration no banco a edge para, em vez de sobrescrever");
});
