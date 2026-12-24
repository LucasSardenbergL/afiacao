// /simulate e /reconcile leem com service_role o que a RLS reserva ao master (lote 10):
// employee → 403 sem nenhuma leitura ou escrita; master passa do gate (o controle).
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness({ ...ENV_TESTE, SUPABASE_ANON_KEY: "anon-de-teste" });
await import(new URL("./index.ts", import.meta.url).href);
const handler = h.handler();
const chamar = (rota: string, jwt: string) =>
  handler(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/tint-sync-agent/${rota}`, {
    method: "POST",
    headers: { "content-type": "application/json", Authorization: `Bearer ${jwt}` },
    body: "{}",
  }));

for (const [rota, falta] of [["simulate", "setting_id required"], ["reconcile", "sync_run_id required"]]) {
  Deno.test({
    name: `/${rota}: employee e customer → 403 sem efeito; master passa do gate`,
    sanitizeOps: false,
    sanitizeResources: false,
    fn: async () => {
      for (const jwt of ["jwt-employee", "jwt-customer"]) {
        h.limpar();
        const r = await chamar(rota, jwt);
        igual(r.status, 403, `${jwt}: ${await r.text()}`);
        igual(h.chamadasForaDoGate().length, 0, `${jwt}: nenhum efeito`);
      }
      h.limpar();
      const r = await chamar(rota, "jwt-master");
      const texto = await r.text();
      igual(r.status, 400, texto);
      igual(texto.includes(falta), true, texto);
    },
  });
}
