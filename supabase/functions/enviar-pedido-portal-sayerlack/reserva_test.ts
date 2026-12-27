// deno test --no-remote --allow-read=supabase/functions supabase/functions/enviar-pedido-portal-sayerlack/
// HANDLER real, Supabase simulado: quem a edge RESERVA e o que ela responde quando não reserva nada.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness({
  ...ENV_TESTE, BROWSERLESS_TOKEN: "t", SAYERLACK_PORTAL_USER: "u", SAYERLACK_PORTAL_PASS: "p",
  SAYERLACK_PORTAL_URL: "https://portal-de-teste.invalid", SAYERLACK_PORTAL_CLIENTE_CODIGO: "1",
});
// Query própria: o `index_test.ts` importa o mesmo módulo, e o cache não chamaria `Deno.serve` de novo.
await import(new URL("./index.ts?reserva", import.meta.url).href);

const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { "content-type": "application/json" } });
const LINHA = { id: 700, empresa: "OBEN", fornecedor_nome: "RENNER SAYERLACK S/A", status_envio_portal: "pendente_envio_portal", portal_tentativas: 0, portal_protocolo: null };

async function chamar(corpo: Record<string, unknown>, rpc: Record<string, () => Response>) {
  h.limpar();
  const rpcs: string[] = [];
  let filaPorFora = 0;
  let pMax: unknown;
  h.responderForaDoGate(async (r) => {
    const u = new URL(r.url);
    const rota = u.pathname.replace("/rest/v1/", "");
    if (rota === "rpc/sayerlack_senha_portal_credencial") return json([{ senha: "s", origem: "vault", bloqueio: null }]);
    if (rota.startsWith("rpc/envio_portal_")) {
      rpcs.push(rota.slice(4));
      if (rota.endsWith("lock_candidatos")) pMax = (await r.json()).p_max;
      return (rpc[rota.slice(4)] ?? (() => json([])))();
    }
    if (rota === "pedido_compra_sugerido" && r.method === "GET") {
      if (u.searchParams.has("status")) filaPorFora++;
      return json((r.headers.get("accept") ?? "").includes("vnd.pgrst.object") ? LINHA : [LINHA]);
    }
    return json([]);
  });
  const r = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/enviar-pedido-portal-sayerlack`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
    body: JSON.stringify(corpo),
  }));
  return { status: r.status, corpo: await r.json(), rpcs, filaPorFora, pMax };
}
const teste = (nome: string, fn: () => Promise<void>) => Deno.test({ name: `reserva: ${nome}`, fn, sanitizeOps: false, sanitizeResources: false });

teste("lote com a RPC em erro → 503, sem ler a fila por fora da trava", async () => {
  for (const async_mode of [true, false]) {
    const s = await chamar({ async_mode }, { envio_portal_lock_candidatos: () => json({ message: "lock timeout", code: "55P03" }, 500) });
    igual([s.status, s.rpcs, s.filaPorFora], [503, ["envio_portal_lock_candidatos"], 0], `async=${async_mode}`);
  }
});

teste("lote reservado é enviado sem segundo claim, um por execução", async () => {
  const s = await chamar({ async_mode: true }, { envio_portal_lock_candidatos: () => json([LINHA]) });
  igual([s.status, s.corpo.accepted, s.corpo.pedido_ids, s.rpcs, s.pMax], [202, true, [700], ["envio_portal_lock_candidatos"], 1], "async");
  const d = await chamar({}, { envio_portal_lock_candidatos: () => json([LINHA]) });
  igual([d.status, d.corpo.processados, d.rpcs], [200, 1, ["envio_portal_lock_candidatos"]], "síncrono");
});

teste("individual sem reserva → accepted false e o id em nao_reservados", async () => {
  const s = await chamar({ pedido_id: 700, async_mode: true }, {});
  igual([s.status, s.corpo.accepted, s.corpo.pedido_ids, s.corpo.nao_reservados, s.rpcs], [202, false, [], [700], ["envio_portal_claim_ids"]], "recusado");
});

teste("individual reservado → accepted true com o id", async () => {
  const s = await chamar({ pedido_id: 700, async_mode: true }, { envio_portal_claim_ids: () => json([{ id: 700 }]) });
  igual([s.status, s.corpo.accepted, s.corpo.pedido_ids], [202, true, [700]], "reservado");
});
