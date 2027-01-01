// PARAR vale para texto livre (lote 10): a conversa em opt-out recusa ANTES do provedor; as outras conversas do mesmo
// telefone são do veto do banco (db/test-whatsapp-texto-reserva.sh). Falha ao conferir também não envia.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness({ ...ENV_TESTE, D360_API_KEY: "d360-de-teste", D360_BASE_URL: "https://waba.exemplo.test" });
await import(new URL("./index.ts", import.meta.url).href);
const handler = h.handler();
const json = (v: unknown, status = 200) =>
  new Response(JSON.stringify(v), { status, headers: { "content-type": "application/json" } });

const VETO = "/rest/v1/rpc/whatsapp_texto_veto";
async function enviar(cenario: { status: string; veto?: Response; respeitaSinal?: boolean }) {
  h.limpar();
  let vetoCorpo = "";
  h.responderForaDoGate(async (r) => {
    const { pathname, host } = new URL(r.url);
    if (pathname === "/rest/v1/whatsapp_conversations" && r.method === "GET") {
      return json({ phone_e164: "+5537999990000", phone_key: "37999990000", opt_in_status: cenario.status, last_inbound_at: new Date().toISOString() });
    }
    if (pathname === "/rest/v1/rpc/whatsapp_texto_reservar") {
      return json([{ resultado: "reservado", envio_id: "e1", status_existente: null, wa_message_id: null }]);
    }
    if (pathname === "/rest/v1/rpc/whatsapp_texto_finalizar") return json(true);
    if (pathname === VETO) {
      vetoCorpo = await r.text();
      if (cenario.respeitaSinal) r.signal.throwIfAborted();
      return cenario.veto ?? json("livre");
    }
    if (!host.includes("supabase")) return json({ messages: [{ id: "wamid.1" }] });
    return json([]);
  });
  const r = await handler(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/whatsapp-send`, {
    method: "POST",
    headers: { "content-type": "application/json", Authorization: "Bearer jwt-employee" },
    body: JSON.stringify({ conversationId: "c1", text: "oi", chave: "11111111-1111-4111-8111-111111111111" }),
  }));
  const rotas = h.chamadasForaDoGate().map((c) => new URL(c.url).pathname);
  const aoProvedor = h.chamadasForaDoGate().filter((c) => !new URL(c.url).host.includes("supabase")).length;
  return { status: r.status, corpo: await r.json(), aoProvedor, rotas, vetoCorpo };
}
const t = (name: string, fn: () => Promise<void>) => Deno.test({ name, fn, sanitizeOps: false, sanitizeResources: false });

t("conversa em opt-out → 409 e nada vai ao provedor", async () => {
  const r = await enviar({ status: "opt_out" });
  igual([r.status, r.corpo.error, r.aoProvedor].join(), "409,opt_out,0", "recusa");
});
t("controle: sem opt-out a mensagem sai", async () => {
  const r = await enviar({ status: "opt_in" });
  igual([r.status, r.corpo.ok, r.aoProvedor].join(), "200,true,1", "envio");
});

// PARAR recebido e ainda não registrado (o registro falhou): opt_in_status ainda não mudou, mas o banco já sabe.
for (const motivo of ["parada_sem_fato", "parada_sem_fato_cliente", "parada_sem_telefone", "linha_incoerente", "inbound_nao_reconciliado"]) {
  t(`pendência ${motivo} → 409 e nada vai ao provedor`, async () => {
    const r = await enviar({ status: "opt_in", veto: json(motivo) });
    igual([r.status, r.corpo.error, r.corpo.motivo, r.aoProvedor].join(), `409,parada_pendente,${motivo},0`, "recusa");
  });
}
t("PARAR registrado entre a 1ª leitura e o envio → 409 opt_out", async () => {
  const r = await enviar({ status: "opt_in", veto: json("opt_out") });
  igual([r.status, r.corpo.error, r.aoProvedor].join(), "409,opt_out,0", "recusa");
});
for (const [nome, veto] of [
  ["erro do banco", () => json({ message: "x", code: "57014" }, 500)],
  ["função ainda não aplicada", () => json({ message: "x", code: "PGRST202" }, 404)],
  ["nulo", () => json(null)],
  ["lista vazia", () => json([])],
  ["vazio", () => json("")],
] as Array<[string, () => Response]>) {
  t(`veto não conferido (${nome}) → 500 e nada vai ao provedor`, async () => {
    const r = await enviar({ status: "opt_in", veto: veto() });
    igual([r.status, r.corpo.error, r.aoProvedor].join(), "500,falha ao conferir opt-out,0", "fail-closed");
  });
}
t("o veto é a última ida ao banco antes do provedor", async () => {
  const r = await enviar({ status: "opt_in" });
  igual(r.rotas.slice(r.rotas.indexOf("/messages") - 1, r.rotas.indexOf("/messages") + 1).join(), `${VETO},/messages`, "ordem");
  igual(r.vetoCorpo, '{"p_envio":"e1","p_chave_telefone":"37999990000"}', "o veto confere o envio e o telefone do POST");
});
t("banco mudo: a conferência do veto tem prazo de 3 s ⇒ 500 e nada vai ao provedor", async () => {
  const real = AbortSignal.timeout;
  const prazos: number[] = [];
  AbortSignal.timeout = (ms: number) => { prazos.push(ms); return AbortSignal.abort(new DOMException("Signal timed out.", "TimeoutError")); };
  try {
    const r = await enviar({ status: "opt_in", respeitaSinal: true });
    igual([prazos.slice(0, 3).join(), r.status, r.corpo.error, r.aoProvedor].join(), "5000,5000,3000,500,falha ao conferir opt-out,0", "prazo");
  } finally {
    AbortSignal.timeout = real;
  }
});
