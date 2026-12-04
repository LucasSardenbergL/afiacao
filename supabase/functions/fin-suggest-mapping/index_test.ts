// Teste NEGATIVO do HANDLER: sem credencial → 401 e ZERO efeito (nenhum fetch: nem Supabase, nem
// Omie, nem portal). Nasceu ANTES da troca da cópia local de `authorizeCronOrStaff` pela canônica
// (`_shared/auth.ts`): `if (!(await authorizeCronOrStaff(req)))` com `AuthResult` deixa `{ok:false}`
// truthy e ABRE a edge — este teste é quem fica vermelho nesse caso (falsificado no PR do lote H).
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/fin-suggest-mapping/
import { instalarHarness, registrarCasosDeGate } from "../_shared/harness-handler_test.ts";
import { VERSAO } from "./versao.ts";

const h = instalarHarness();
// Import COMPUTADO de propósito: o `deno test` type-checa só o grafo ESTÁTICO, e o type-check do
// `index.ts` é do gate `edges:typecheck` (lock próprio; aqui o npm resolve pelo `node_modules` do
// bun, versão diferente → TS2322 falsos). Em runtime o módulo carrega igual.
await import(new URL("./index.ts", import.meta.url).href);

registrarCasosDeGate("fin-suggest-mapping", h, VERSAO);

// ── v1.4 (parecer Codex do #4299): o HANDLER, com PostgREST simulado, devolve a cruzada como
// `media` e nada `alta`. Teste de texto não basta: desligar a cruzada em memória o deixava verde.
Deno.test("v1.4 handler: INSS da SC — cruzada vem 'media'; Comissões sem sugestão; DIFAL → ded_icms", async () => {
  const json = (v: unknown) => new Response(JSON.stringify(v), { status: 200, headers: { "content-type": "application/json" } });
  h.limpar();
  h.responderForaDoGate((r) => {
    const u = new URL(r.url);
    if (Number(u.searchParams.get("offset") ?? "0") > 0) return json([]);
    if (u.pathname === "/rest/v1/rpc/fin_categorias_sem_mapping") {
      return json([
        { omie_codigo: "2.03.06", categoria_nome: "", valor_periodo: 1000 },
        { omie_codigo: "2.02.01", categoria_nome: "", valor_periodo: 500 },
        { omie_codigo: "2.06.09", categoria_nome: "", valor_periodo: 300 },
      ]);
    }
    if (u.pathname === "/rest/v1/fin_categoria_dre_mapping") {
      return json([
        { company: "colacor", omie_codigo: "2.03.06", dre_linha: "despesas_administrativas" },
        { company: "oben", omie_codigo: "2.03.06", dre_linha: "despesas_administrativas" },
      ]);
    }
    if (u.pathname === "/rest/v1/fin_categorias") {
      return json([
        { company: "colacor", omie_codigo: "2.03.06", descricao: "INSS" },
        { company: "colacor_sc", omie_codigo: "2.02.01", descricao: "Comissões" },
        { company: "colacor_sc", omie_codigo: "2.03.06", descricao: "INSS" },
        { company: "colacor_sc", omie_codigo: "2.06.09", descricao: "ICMS Diferença de alíquota" },
        { company: "oben", omie_codigo: "2.03.06", descricao: "INSS" },
      ]);
    }
    return new Response("{}", { status: 500 });
  });
  const res = await h.handler()(new Request("https://x/fin-suggest-mapping?company=colacor_sc&ano=2026&mes=11", {
    headers: { Authorization: "Bearer jwt-employee" },
  }));
  if (res.status !== 200) throw new Error(`MARCA_STATUS ${res.status} ${await res.text()}`);
  const { suggestions } = await res.json() as { suggestions: Array<{ omie_codigo: string; sugestao: { linha_dre: string | null; confianca: string } }> };
  const por = Object.fromEntries(suggestions.map((s) => [s.omie_codigo, s.sugestao]));
  if (suggestions.some((s) => s.sugestao.confianca === "alta")) throw new Error("MARCA_ALTA_NA_RESPOSTA");
  if (por["2.03.06"]?.linha_dre !== "despesas_administrativas" || por["2.03.06"]?.confianca !== "media") {
    throw new Error(`MARCA_CRUZADA_AUSENTE ${JSON.stringify(por["2.03.06"])}`);
  }
  if (por["2.02.01"]?.linha_dre !== null) throw new Error(`MARCA_COMISSOES ${JSON.stringify(por["2.02.01"])}`);
  if (por["2.06.09"]?.linha_dre !== "ded_icms") throw new Error(`MARCA_DIFAL ${JSON.stringify(por["2.06.09"])}`);
});
