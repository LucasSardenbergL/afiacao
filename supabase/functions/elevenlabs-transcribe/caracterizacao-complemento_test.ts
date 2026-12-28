// Complemento da `caracterizacao_test.ts`, que não se edita: duas lacunas apontadas pelo Codex na F1.5. Foi
// rodado também contra a edge de ANTES do módulo (`06a9c8184`), com o mesmo resultado. Áudio inventado.
import { ENV_TESTE, igual, instalarHarness, USUARIOS_TESTE } from "../_shared/harness-handler_test.ts";

const h = instalarHarness({ ...ENV_TESTE, SUPABASE_ANON_KEY: "anon-de-teste", ELEVENLABS_API_KEY: "chave-de-teste" });
await import(new URL("./index.ts", import.meta.url).href);

const b64 = (o: unknown) => btoa(JSON.stringify(o)).replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
const JWT = `${b64({ alg: "HS256", typ: "JWT" })}.${b64({ exp: 4102444800, sub: "u-ditado" })}.YXNzaW5hdHVyYQ`;
USUARIOS_TESTE[JWT] = { id: "u-ditado", roles: [] };

const sha = async (b: BufferSource) => [...new Uint8Array(await crypto.subtle.digest("SHA-256", b))].join(",");

Deno.test("caracterização: cota é cobrada do usuário do token, nesta função, com a service role; 10 MB chegam íntegros", async () => {
  const grande = new Uint8Array(10 * 1024 * 1024);
  for (let i = 0; i < grande.length; i += 997) grande[i] = i % 251;
  let cota: unknown;
  let recebido = "";
  h.responderForaDoGate(async (r) => {
    if (r.url.startsWith("https://api.elevenlabs.io/")) {
      recebido = await sha(await ((await r.formData()).get("file") as File).arrayBuffer());
      return Response.json({ text: "oi", words: [] });
    }
    cota = [r.headers.get("authorization"), await r.json()];
    return Response.json({ permitido: true, usado_hora: 1, limite_hora: 30, usado_dia: 1, limite_dia: 100 });
  });
  const form = new FormData();
  form.append("audio", new File([grande], "a.webm", { type: "audio/webm" }));
  const r = await h.handler()(
    new Request("https://ref-de-teste.supabase.co/functions/v1/elevenlabs-transcribe", {
      method: "POST",
      headers: { Authorization: `Bearer ${JWT}` },
      body: form,
    }),
  );
  igual([r.status, await r.json()], [200, { text: "oi", words: [] }], "resposta");
  igual(cota, [
    "Bearer service-role-de-teste",
    { p_user_id: "u-ditado", p_funcao: "elevenlabs-transcribe" },
  ], "cota");
  igual(recebido === await sha(grande), true, "conteúdo de 10 MB");
});
