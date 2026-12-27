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

/** Run até a porta do portal. `linhas` é o que o banco devolve quando o robô confere a reserva pela última vez. */
async function ateOPortal(conferencia: () => Response) {
  h.limpar();
  let browserless = 0;
  const patches: Array<{ filtro: string; corpo: Record<string, unknown> }> = [];
  h.responderForaDoGate(async (r) => {
    const u = new URL(r.url);
    if (u.hostname.includes("browserless")) {
      browserless++;
      return new Response("sem token", { status: 401 });
    }
    const rota = u.pathname.replace("/rest/v1/", "");
    if (rota === "rpc/sayerlack_senha_portal_credencial") return json([{ senha: "s", origem: "vault", bloqueio: null }]);
    if (rota === "rpc/envio_portal_claim_ids") return json([{ id: 700 }]);
    if (rota === "pedido_compra_item") return json([{ id: 1, sku_codigo_omie: "7614", sku_descricao: "VERNIZ", qtde_final: 2, fator_embalagem_portal: null }]);
    if (rota === "sku_fornecedor_externo") return json([{ sku_omie: "7614", sku_portal: "X.1", unidade_portal: "UN", fator_conversao: 1, ativo: true }]);
    if (rota === "pedido_compra_sugerido" && r.method === "PATCH") {
      const corpo = await r.json();
      patches.push({ filtro: decodeURIComponent(u.search), corpo });
      return corpo.status_envio_portal === "enviando_portal" ? conferencia() : json([{ id: 700 }]);
    }
    if (rota === "pedido_compra_sugerido") return json((r.headers.get("accept") ?? "").includes("vnd.pgrst.object") ? LINHA : [LINHA]);
    return json([]);
  });
  const r = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/enviar-pedido-portal-sayerlack`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
    body: JSON.stringify({ pedido_id: 700, async_mode: false }),
  }));
  const corpo = await r.json();
  return { browserless, patches, corpo };
}

teste("CONTROLE: pedido ainda reservado → chama o portal", async () => {
  const s = await ateOPortal(() => json([{ id: 700 }]));
  igual(s.browserless, 1, "chamou o Browserless");
  const f = s.patches[0].filtro;
  igual(typeof s.patches[0].corpo.atualizado_em, "string", "o watchdog conta do envio");
  igual([f.includes("id=eq.700"), f.includes("status_envio_portal=eq.enviando_portal"), f.includes("status=in.(aprovado_aguardando_disparo,disparado,falha_envio)")], [true, true, true], `a conferência é condicional: ${f}`);
});

teste("pedido cancelado ou dado como incerto depois da reserva → não chama o portal nem grava", async () => {
  const s = await ateOPortal(() => json([]));
  igual([s.browserless, s.patches.length, s.corpo.detalhes?.[0]?.status_final], [0, 1, "reserva_perdida"], "nada enviado, só a conferência");
});

teste("conferência com erro do banco → não chama o portal e volta à fila", async () => {
  const s = await ateOPortal(() => json({ message: "boom", code: "57014" }, 500));
  const u = s.patches.at(-1)!;
  igual([s.browserless, u.corpo.status_envio_portal, u.filtro.includes("status_envio_portal=eq.enviando_portal")], [0, "erro_retentavel", true], "nada enviado, e só volta à fila se ainda é deste run");
});

teste("watchdog não marca o pedido que renovou o carimbo depois da leitura", async () => {
  for (const [marcados, esperado] of [[[], 0], [[{ id: 700 }], 1]] as const) {
    h.limpar();
    let filtro = "", tentativas = 0;
    h.responderForaDoGate((r) => {
      const u = new URL(r.url);
      const rota = u.pathname.replace("/rest/v1/", "");
      if (rota === "pedidos_portal_tentativas") tentativas++;
      if (rota === "pedido_compra_sugerido" && r.method === "PATCH") {
        filtro = decodeURIComponent(u.search);
        return json(marcados);
      }
      return json(rota === "pedido_compra_sugerido" ? [{ id: 700 }] : []);
    });
    const r = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/enviar-pedido-portal-sayerlack`, {
      method: "POST",
      headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
      body: JSON.stringify({ watchdog: true }),
    }));
    igual([(await r.json()).conciliacao, tentativas > 0, filtro.includes("atualizado_em=lt.")], [esperado, esperado === 1, true], `marcados=${marcados.length}`);
  }
});
