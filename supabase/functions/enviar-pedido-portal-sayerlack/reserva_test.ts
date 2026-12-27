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
  let leuPedido = 0;
  h.responderForaDoGate((r) => {
    const u = new URL(r.url);
    const rota = u.pathname.replace("/rest/v1/", "");
    if (rota === "rpc/sayerlack_senha_portal_credencial") return json([{ senha: "s", origem: "vault", bloqueio: null }]);
    if (rota.startsWith("rpc/envio_portal_")) {
      rpcs.push(rota.slice(4));
      return (rpc[rota.slice(4)] ?? (() => json([])))();
    }
    if (rota === "pedido_compra_sugerido" && r.method === "GET") {
      leuPedido++;
      return json((r.headers.get("accept") ?? "").includes("vnd.pgrst.object") ? LINHA : [LINHA]);
    }
    return json([]);
  });
  const r = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/enviar-pedido-portal-sayerlack`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
    body: JSON.stringify(corpo),
  }));
  return { status: r.status, corpo: await r.json(), rpcs, leuPedido };
}
const teste = (nome: string, fn: () => Promise<void>) => Deno.test({ name: `reserva: ${nome}`, fn, sanitizeOps: false, sanitizeResources: false });

teste("sem pedido_id → 410, sem reservar nem ler a fila", async () => {
  for (const async_mode of [true, false]) {
    const s = await chamar({ async_mode }, { envio_portal_lock_candidatos: () => json([LINHA]) });
    igual([s.status, s.rpcs, s.leuPedido], [410, [], 0], `async=${async_mode}`);
  }
});

teste("trava ocupada pelo gerador → 202 recusado, para o disparo não gravar falha", async () => {
  const s = await chamar({ pedido_id: 700, async_mode: true }, { envio_portal_claim_ids: () => json({ message: "lock timeout", code: "55P03" }, 500) });
  igual([s.status, s.corpo.accepted, s.corpo.pedido_ids, s.corpo.trava_ocupada], [202, false, [], true], "ocupada");
  const e = await chamar({ pedido_id: 700, async_mode: true }, { envio_portal_claim_ids: () => json({ message: "boom", code: "42883" }, 500) });
  igual(e.status, 500, "controle: outro erro continua erro");
});

teste("individual sem reserva → accepted false e o id em nao_reservados", async () => {
  const s = await chamar({ pedido_id: 700, async_mode: true }, {});
  igual([s.status, s.corpo.accepted, s.corpo.pedido_ids, s.corpo.nao_reservados, s.rpcs], [202, false, [], [700], ["envio_portal_claim_ids"]], "recusado");
});

teste("individual reservado → accepted true com o id", async () => {
  const s = await chamar({ pedido_id: 700, async_mode: true }, { envio_portal_claim_ids: () => json([{ id: 700 }]) });
  igual([s.status, s.corpo.accepted, s.corpo.pedido_ids], [202, true, [700]], "reservado");
});
