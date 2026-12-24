// O cron chama sem corpo: isso tem de seguir o fluxo normal, e só a sonda explícita devolve a versão.
import { VERSAO } from "./versao.ts";

let handler: ((r: Request) => Response | Promise<Response>) | null = null;
const serveReal = Deno.serve;
const envReal = Deno.env.get;
const fetchReal = globalThis.fetch;

const ENV: Record<string, string> = {
  SUPABASE_URL: "http://banco.local", SUPABASE_SERVICE_ROLE_KEY: "chave-de-teste", CRON_SECRET: "segredo-de-teste",
};

async function chamar(body: string | undefined): Promise<{ status: number; json: Record<string, unknown>; leituras: number }> {
  let leituras = 0;
  Deno.env.get = (k: string) => ENV[k];
  globalThis.fetch = ((u: RequestInfo | URL) => {
    if (String(u instanceof Request ? u.url : u).includes("/farmer_calls")) leituras++;
    return Promise.resolve(new Response("[]", { status: 200, headers: { "Content-Type": "application/json" } }));
  }) as typeof fetch;
  try {
    const r = await handler!(new Request("http://edge.local/", { method: "POST", headers: { "x-cron-secret": ENV.CRON_SECRET }, body }));
    return { status: r.status, json: await r.json(), leituras };
  } finally {
    Deno.env.get = envReal;
    globalThis.fetch = fetchReal;
  }
}

function igual(a: unknown, b: unknown, m: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${m}: ${JSON.stringify(a)} != ${JSON.stringify(b)}`);
}

// deno-lint-ignore no-explicit-any
(Deno as any).serve = (h: typeof handler) => { handler = h; return {}; };
// `_shared/auth.ts` lê o ambiente já na importação, e a suíte do CI roda sem `--allow-env`.
Deno.env.get = (k: string) => ENV[k];
await import("./index.ts");
Deno.env.get = envReal;
// deno-lint-ignore no-explicit-any
(Deno as any).serve = serveReal;

for (const [nome, body] of [["sem corpo", undefined], ["corpo vazio", "{}"]] as const) {
  Deno.test(`cron ${nome}: segue o fluxo e lê as ligações`, async () => {
    const r = await chamar(body);
    igual([r.status, r.json.ok, r.json.alvos, r.json.versao, r.leituras], [200, true, 0, VERSAO, 1], "fluxo normal");
  });
}

Deno.test("sonda: devolve a versão sem ler ligação nenhuma", async () => {
  const r = await chamar('{"probe":true}');
  igual([r.status, r.json.versao, r.json.edge, r.leituras], [200, VERSAO, "sinais-batch", 0], "sonda");
});
