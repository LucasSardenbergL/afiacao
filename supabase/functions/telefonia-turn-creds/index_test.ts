// Teste do HANDLER `telefonia-turn-creds`: gate canônico (casos padrão do harness, inclusive a sonda
// por cron) + só staff COM ramal recebe credencial; sem secret → 200 `ok:false` sem chamar a Cloudflare.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/telefonia-turn-creds/
import { ENV_TESTE, igual, instalarHarness, registrarCasosDeGate } from "../_shared/harness-handler_test.ts";
import { VERSAO } from "./versao.ts";

const env: Record<string, string> = { ...ENV_TESTE };
const h = instalarHarness(env);
// Import COMPUTADO de propósito (ver fin-period-override/index_test.ts): o type-check do index.ts é do edges:typecheck.
await import(new URL("./index.ts", import.meta.url).href);

registrarCasosDeGate("telefonia-turn-creds", h, VERSAO);

const url = `${ENV_TESTE.SUPABASE_URL}/functions/v1/telefonia-turn-creds`;
const post = (headers: Record<string, string>, corpo: unknown = {}) =>
  new Request(url, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(corpo) });

const RESPOSTA_CF = {
  iceServers: [
    { urls: ["stun:stun.cloudflare.com:3478"] },
    { urls: ["turns:turn.cloudflare.com:443?transport=tcp"], username: "u", credential: "c" },
  ],
};

/** Simula PostgREST (ramal) e Cloudflare. `comRamal` = ids com linha em vendor_sip_credentials. */
function simular(opts: { comRamal: string[]; cfStatus?: number; ramalStatus?: number }) {
  h.responderForaDoGate((r) => {
    const u = new URL(r.url);
    if (u.pathname === "/rest/v1/vendor_sip_credentials") {
      if (opts.ramalStatus) return new Response("{}", { status: opts.ramalStatus });
      const id = /user_id=eq\.([^&]+)/.exec(u.search)?.[1];
      const linhas = opts.comRamal.includes(String(id)) ? [{ user_id: id }] : [];
      return new Response(JSON.stringify(linhas), { status: 200 });
    }
    if (u.hostname === "rtc.live.cloudflare.com") {
      return new Response(JSON.stringify(RESPOSTA_CF), { status: opts.cfStatus ?? 201 });
    }
    return new Response("{}", { status: 500 });
  });
}
const chamouCloudflare = () => h.chamadasForaDoGate().some((r) => new URL(r.url).hostname === "rtc.live.cloudflare.com");

function comSecrets(on: boolean) {
  if (on) {
    env.CLOUDFLARE_TURN_KEY_ID = "key-teste";
    env.CLOUDFLARE_TURN_KEY_API_TOKEN = "token-teste";
  } else {
    delete env.CLOUDFLARE_TURN_KEY_ID;
    delete env.CLOUDFLARE_TURN_KEY_API_TOKEN;
  }
}

Deno.test("turn: cron e service_role passam no gate mas não recebem credencial (403, sem Cloudflare)", async () => {
  comSecrets(true);
  simular({ comRamal: ["u-employee"] });
  const casos: Record<string, string>[] = [
    { "x-cron-secret": ENV_TESTE.CRON_SECRET },
    { Authorization: `Bearer ${ENV_TESTE.SUPABASE_SERVICE_ROLE_KEY}` },
  ];
  for (const headers of casos) {
    h.limpar();
    const r = await h.handler()(post(headers));
    igual(r.status, 403, "status");
    igual((await r.json()).codigo, "sem_usuario", "codigo");
    igual(chamouCloudflare(), false, "não chamou a Cloudflare");
  }
});

Deno.test("turn: staff SEM ramal → 403 sem_ramal, sem Cloudflare", async () => {
  comSecrets(true);
  simular({ comRamal: [] });
  h.limpar();
  const r = await h.handler()(post({ Authorization: "Bearer jwt-employee" }));
  igual(r.status, 403, "status");
  igual((await r.json()).codigo, "sem_ramal", "codigo");
  igual(chamouCloudflare(), false, "não chamou a Cloudflare");
});

Deno.test("turn: leitura do ramal falhou → 500, nunca credencial", async () => {
  comSecrets(true);
  simular({ comRamal: ["u-employee"], ramalStatus: 503 });
  h.limpar();
  const r = await h.handler()(post({ Authorization: "Bearer jwt-employee" }));
  igual(r.status, 500, "status");
  igual((await r.json()).codigo, "falha_ramal", "codigo");
  igual(chamouCloudflare(), false, "não chamou a Cloudflare");
});

Deno.test("turn: com ramal e sem secret → 200 ok:false turn_nao_configurado (dormente não é falha HTTP)", async () => {
  comSecrets(false);
  simular({ comRamal: ["u-employee"] });
  h.limpar();
  const r = await h.handler()(post({ Authorization: "Bearer jwt-employee" }));
  igual(r.status, 200, "status");
  const corpo = await r.json();
  igual(corpo.ok, false, "ok");
  igual(corpo.codigo, "turn_nao_configurado", "codigo");
  igual("iceServers" in corpo, false, "sem credencial no corpo");
  igual(chamouCloudflare(), false, "não chamou a Cloudflare");
});

Deno.test("turn: com ramal e secret → 200 com iceServers filtrados, expiraEm e no-store", async () => {
  comSecrets(true);
  simular({ comRamal: ["u-employee"] });
  h.limpar();
  const r = await h.handler()(post({ Authorization: "Bearer jwt-employee" }));
  igual(r.status, 200, "status");
  igual(r.headers.get("Cache-Control"), "no-store", "no-store");
  const corpo = await r.json();
  igual(corpo.iceServers, RESPOSTA_CF.iceServers, "iceServers");
  igual(typeof corpo.expiraEm, "string", "expiraEm");
  const cf = h.chamadasForaDoGate().find((x) => new URL(x.url).hostname === "rtc.live.cloudflare.com");
  igual(cf?.headers.get("Authorization"), "Bearer token-teste", "token só no header para a Cloudflare");
});

Deno.test("turn: Cloudflare recusou → 502 com o status no código", async () => {
  comSecrets(true);
  simular({ comRamal: ["u-employee"], cfStatus: 401 });
  h.limpar();
  const r = await h.handler()(post({ Authorization: "Bearer jwt-employee" }));
  igual(r.status, 502, "status");
  igual((await r.json()).codigo, "cloudflare_401", "codigo");
});
