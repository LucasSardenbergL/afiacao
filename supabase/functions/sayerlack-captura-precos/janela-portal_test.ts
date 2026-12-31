// 27/12/2026 (domingo): duas buscas gastaram ~4 min cada contra o portal desligado e gravaram "a leitura falhou".
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/sayerlack-captura-precos/
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";
import * as original from "../disparar-pedidos-aprovados/janela-portal.ts";
import { portalSayerlackFechado } from "./janela-portal.ts";

const h = instalarHarness({
  ...ENV_TESTE,
  SAYERLACK_PORTAL_USER: "u", SAYERLACK_PORTAL_URL: "https://portal.test", SAYERLACK_PORTAL_CLIENTE_CODIGO: "1",
  BROWSERLESS_TOKEN: "t",
});
await import(new URL("./index.ts", import.meta.url).href);
const handler = h.handler();

const DateReal = Date;
async function chamarEm(iso: string, corpo: unknown) {
  const fixo = DateReal.parse(iso);
  h.limpar();
  globalThis.Date = class extends DateReal {
    constructor(...a: unknown[]) {
      if (a.length === 0) super(fixo);
      else super(...(a as [string]));
    }
    static override now() {
      return fixo;
    }
  } as DateConstructor;
  try {
    const r = await handler(
      new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/sayerlack-captura-precos`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
        body: JSON.stringify(corpo),
      }),
    );
    return { status: r.status, corpo: await r.json() };
  } finally {
    globalThis.Date = DateReal;
  }
}

Deno.test("paridade: cópia local = função original em cada hora da semana", () => {
  const t0 = DateReal.parse("2026-12-21T03:00:00Z");
  let fechadas = 0;
  for (let i = 0; i < 24 * 7; i++) {
    const d = new DateReal(t0 + i * 3600_000);
    igual(portalSayerlackFechado(d), original.portalSayerlackFechado(d), d.toISOString());
    if (portalSayerlackFechado(d)) fechadas++;
  }
  igual(fechadas, 42, "sábado 12h → segunda 6h são 42 horas");
});

for (const modo of ["sem_preco", "full", "spike"]) {
  Deno.test(`${modo} com o portal fechado: recusa sem NENHUM request (nem rodada, nem navegador)`, async () => {
    const r = await chamarEm("2026-12-27T14:41:00Z", { modo, disparo: "manual" }); // domingo 11h41 SP
    igual([r.status, r.corpo.ok, r.corpo.motivo], [200, false, "portal_fechado"], "resposta");
    igual(h.chamadas.map((c) => c.url), [], "nada pode sair");
  });
}

Deno.test("CONTROLE: segunda 6h01, a mesma chamada passa da janela e segue o fluxo", async () => {
  const r = await chamarEm("2026-12-28T09:01:00Z", { modo: "sem_preco", disparo: "manual" });
  igual(r.corpo.motivo === "portal_fechado", false, "não pode recusar com o portal aberto");
  igual(h.chamadas.length > 0, true, "o fluxo precisa ter saído para o banco");
});
