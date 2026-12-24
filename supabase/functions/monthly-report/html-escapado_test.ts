// Nome do cliente, nome e código da ferramenta vêm do cadastro que o próprio cliente edita. Aqui o
// handler real monta a prévia com HTML nesses campos: nada pode sair como marcação (lote 10).
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness(ENV_TESTE);
await import(new URL("./index.ts", import.meta.url).href);
const handler = h.handler();
const json = (v: unknown) =>
  new Response(JSON.stringify(v), { status: 200, headers: { "content-type": "application/json", "content-range": "0-0/1" } });

Deno.test({
  name: "prévia: HTML digitado no cadastro sai como texto, nas três faixas de vencimento",
  sanitizeOps: false,
  sanitizeResources: false,
  fn: async () => {
    const dia = 86_400_000;
    const ferramenta = (id: string, emDias: number | null) => ({
      id, user_id: "u-customer", custom_name: `<img src=x onerror=f${id}>`, generated_name: `<img src=x onerror=f${id}>`,
      internal_code: `<b>c${id}</b>`, tool_categories: { name: "Serra" }, last_sharpened_at: null,
      next_sharpening_due: emDias === null ? null : new Date(Date.now() + emDias * dia).toISOString(),
    });
    h.responderForaDoGate((r) => {
      const { pathname, searchParams } = new URL(r.url);
      // Página seguinte vazia: a leitura é paginada até acabar.
      if (Number(searchParams.get("offset") ?? 0) > 0) return json([]);
      if (pathname === "/rest/v1/user_tools") return json([ferramenta("1", -10), ferramenta("2", 3), ferramenta("3", null)]);
      if (pathname === "/rest/v1/profiles") {
        return json([{ user_id: "u-customer", name: "<script>nome</script>", email: "a@b.c", phone: null }]);
      }
      return json([]);
    });
    const r = await handler(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/monthly-report`, {
      method: "POST",
      headers: { "content-type": "application/json", Authorization: "Bearer jwt-employee" },
      body: JSON.stringify({ preview_only: true }),
    }));
    igual(r.status, 200, "status");
    const corpo = await r.json();
    const html: string = corpo.reports?.[0]?.email_html ?? "";
    // Controle: o dado hostil chegou mesmo ao HTML, nas três faixas.
    igual(html.includes("&lt;script&gt;nome"), true, "nome do cliente presente e escapado");
    for (const id of ["1", "2", "3"]) {
      igual(html.includes(`&lt;img src=x onerror=f${id}&gt;`), true, `ferramenta ${id} escapada`);
      igual(html.includes(`&lt;b&gt;c${id}&lt;/b&gt;`), true, `código ${id} escapado`);
    }
    igual(/<script|<img|<b>/i.test(html), false, "nenhuma marcação do cadastro");
  },
});
