import { autorizarArmazemDaNf, type PodeNfeDoUsuario } from "./autorizacao.ts";

const ID = "00000000-0000-0000-0000-0000000000a1";
function igual(a: unknown, b: unknown, msg: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${msg}: esperado ${JSON.stringify(b)}, veio ${JSON.stringify(a)}`);
}
function rpc(resp: { data: unknown; error: unknown } | "lança", chamadas: unknown[] = []): PodeNfeDoUsuario {
  return (args) => {
    chamadas.push(args);
    return resp === "lança" ? Promise.reject(new Error("rede caiu")) : Promise.resolve(resp);
  };
}

Deno.test("1.5-C2a gate: vínculo confirmado → passa, perguntando pela NF certa", async () => {
  const ch: unknown[] = [];
  igual(await autorizarArmazemDaNf(rpc({ data: true, error: null }, ch), ID), { ok: true }, "passa");
  igual(ch, [{ p_nfe_id: ID }], "pergunta pela NF certa");
});

Deno.test("1.5-C2a gate: sem vínculo → 403, nada lido nem enviado", async () => {
  const d = await autorizarArmazemDaNf(rpc({ data: false, error: null }), ID);
  igual(d.ok ? 0 : d.http, 403, "http");
  if (d.ok || !d.error.startsWith("Sem vínculo com o armazém desta NF-e")) throw new Error("marca do ramo 403 ausente");
});

Deno.test("1.5-C2a gate: erro do banco → 500 fail-closed, com a mensagem do PostgREST (não [object Object])", async () => {
  const d = await autorizarArmazemDaNf(rpc({ data: null, error: { message: "permission denied for function recebimento_pode_nfe", code: "42501" } }), ID);
  igual(d.ok ? 0 : d.http, 500, "http");
  if (d.ok || !d.error.includes("permission denied for function recebimento_pode_nfe")) throw new Error("mensagem do erro perdida");
});

Deno.test("1.5-C2a gate: exceção de transporte → 500 fail-closed", async () => {
  const d = await autorizarArmazemDaNf(rpc("lança"), ID);
  igual(d.ok ? 0 : d.http, 500, "http");
  if (d.ok || !d.error.includes("rede caiu")) throw new Error("mensagem da exceção perdida");
});

Deno.test("1.5-C2a gate: resposta fora do contrato (null, 'true', 1, [true]) → 500, nunca passa", async () => {
  for (const data of [null, "true", 1, [true], {}]) {
    const d = await autorizarArmazemDaNf(rpc({ data, error: null }), ID);
    igual(d.ok ? 0 : d.http, 500, `data=${JSON.stringify(data)}`);
    if (d.ok || !d.error.includes("fora do contrato")) throw new Error(`marca do ramo ausente para ${JSON.stringify(data)}`);
  }
});

Deno.test("1.5-C2a gate: id que não é uuid → 400 sem consultar o banco", async () => {
  const ch: unknown[] = [];
  const d = await autorizarArmazemDaNf(rpc({ data: true, error: null }, ch), "abc");
  igual(d.ok ? 0 : d.http, 400, "http");
  igual(ch.length, 0, "zero consultas");
});

// A fiação no index.ts não tem teste de comportamento (Deno.serve): o texto prova que o gate roda com o JWT
// de quem chama e ANTES do diagnóstico e da efetivação — remover ou mover o gate deixa este teste vermelho.
Deno.test("1.5-C2a gate: o index.ts chama o gate com o cliente do USUÁRIO, antes do diagnóstico e da efetivação", () => {
  const src = Deno.readTextFileSync(new URL("./index.ts", import.meta.url));
  const gate = src.indexOf('await autorizarArmazemDaNf((args) => supabaseAuth.rpc("recebimento_pode_nfe", args), nfeRecebimentoId)');
  const recusa = src.indexOf("if (!gate.ok) return jsonRes({ error: gate.error }, gate.http);");
  const diag = src.indexOf("if (body.diagnostico === true) {");
  const efetiva = src.indexOf("const r = await efetivarNfe(body, nfeRecebimentoId, {");
  if (gate < 0 || recusa < 0 || diag < 0 || efetiva < 0) throw new Error(`âncora ausente: gate=${gate} recusa=${recusa} diag=${diag} efetiva=${efetiva}`);
  if (!(gate < recusa && recusa < diag && diag < efetiva)) throw new Error("o gate não está antes do diagnóstico e da efetivação");
});

// Codex C2a P2.2: o gate só vale com a IDENTIDADE do usuário — o cliente que pergunta leva o Authorization de
// quem chama (anon key + JWT). Sem o header, a RPC roda sem `auth.uid()` e o teste acima continuaria verde.
Deno.test("1.5-C2a gate: o cliente do gate (supabaseAuth) é anon key + o Authorization de quem chama", () => {
  const src = Deno.readTextFileSync(new URL("./index.ts", import.meta.url));
  const bloco = `  const supabaseAuth = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_ANON_KEY")!,
    { global: { headers: { Authorization: authHeader } } },
  );`;
  if (!src.includes(bloco)) throw new Error("supabaseAuth sem anon key + Authorization do usuário");
  if ((src.match(/const supabaseAuth = /g) ?? []).length !== 1) throw new Error("supabaseAuth redefinido");
});
