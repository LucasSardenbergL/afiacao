// PARAR vale para texto livre (lote 10): a conversa em opt-out, ou qualquer variante do mesmo telefone,
// recusa ANTES do provedor. Falha ao conferir também não envia. Controle: sem opt-out, a mensagem sai.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness({ ...ENV_TESTE, D360_API_KEY: "d360-de-teste", D360_BASE_URL: "https://waba.exemplo.test" });
await import(new URL("./index.ts", import.meta.url).href);
const handler = h.handler();
const json = (v: unknown, status = 200) =>
  new Response(JSON.stringify(v), { status, headers: { "content-type": "application/json" } });

async function enviar(cenario: { status: string; bloqueios: Response }) {
  h.limpar();
  let filtro = "";
  h.responderForaDoGate((r) => {
    const { pathname, searchParams, host } = new URL(r.url);
    if (pathname === "/rest/v1/whatsapp_conversations" && r.method === "GET") {
      if (searchParams.has("phone_key")) {
        filtro = searchParams.get("phone_key") ?? "";
        return cenario.bloqueios;
      }
      return json({ phone_e164: "+5537999990000", phone_key: "37999990000", opt_in_status: cenario.status, last_inbound_at: new Date().toISOString() });
    }
    if (!host.includes("supabase")) return json({ messages: [{ id: "wamid.1" }] });
    return json([]);
  });
  const r = await handler(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/whatsapp-send`, {
    method: "POST",
    headers: { "content-type": "application/json", Authorization: "Bearer jwt-employee" },
    body: JSON.stringify({ conversationId: "c1", text: "oi" }),
  }));
  const aoProvedor = h.chamadasForaDoGate().filter((c) => !new URL(c.url).host.includes("supabase")).length;
  return { status: r.status, corpo: await r.json(), aoProvedor, filtro };
}
const t = (name: string, fn: () => Promise<void>) => Deno.test({ name, fn, sanitizeOps: false, sanitizeResources: false });

t("conversa em opt-out → 409 e nada vai ao provedor", async () => {
  const r = await enviar({ status: "opt_out", bloqueios: json([]) });
  igual([r.status, r.corpo.error, r.aoProvedor].join(), "409,opt_out,0", "recusa");
});
t("outra conversa do mesmo telefone em opt-out → 409", async () => {
  const r = await enviar({ status: "opt_in", bloqueios: json([{ id: "c2" }]) });
  // A chave com e a sem o 9 do celular têm de ir na consulta.
  igual(["37999990000", "3799990000"].every((k) => r.filtro.includes(k)), true, `variantes em ${r.filtro}`);
  igual([r.status, r.corpo.error, r.aoProvedor].join(), "409,opt_out,0", "recusa");
});
t("não deu para conferir → 500 e nada vai ao provedor", async () => {
  const r = await enviar({ status: "opt_in", bloqueios: json({ message: "x", code: "57014" }, 500) });
  igual([r.status, r.aoProvedor].join(), "500,0", "fail-closed");
});
t("controle: sem opt-out a mensagem sai", async () => {
  const r = await enviar({ status: "opt_in", bloqueios: json([]) });
  igual([r.status, r.corpo.ok, r.aoProvedor].join(), "200,true,1", "envio");
});
