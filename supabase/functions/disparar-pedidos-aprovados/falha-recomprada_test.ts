// deno test --no-remote --allow-read=supabase/functions supabase/functions/disparar-pedidos-aprovados/
// Executa o HANDLER real com o Supabase simulado: o clique em "Re-disparar" de um pedido em falha_envio.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";
import { lerRecompra, mensagemRecomprado } from "./falha-recomprada.ts";

const h = instalarHarness({ ...ENV_TESTE, OMIE_OBEN_APP_KEY: "chave-de-teste", OMIE_OBEN_APP_SECRET: "segredo-de-teste" });
// Query própria: o `index_test.ts` importa o mesmo módulo, e o cache não chamaria `Deno.serve` de novo.
await import(new URL("./index.ts?falha-recomprada", import.meta.url).href);

const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { "content-type": "application/json" } });
const PEDIDO = {
  id: 501, empresa: "OBEN", fornecedor_nome: "FORN F", grupo_codigo: null, data_ciclo: "2026-12-01", valor_total: 100,
  num_skus: 1, status: "falha_envio", portal_protocolo: null, status_envio_portal: "nao_aplicavel", split_parent_id: null,
};

interface Saida { corpo: Record<string, unknown>; status: number; leuItens: boolean; escritas: string[]; log: Record<string, unknown>; perguntas: number }

async function clicar(rpc: () => Response, pedido: Record<string, unknown> = {}, extra: Record<string, unknown> = {}): Promise<Saida> {
  h.limpar();
  const escritas: string[] = [];
  let log: Record<string, unknown> = {};
  let leuItens = false;
  let perguntas = 0;
  h.responderForaDoGate(async (r) => {
    const u = new URL(r.url);
    const rota = u.pathname.replace("/rest/v1/", "");
    if (rota === "sync_reprocess_log") {
      log = await r.json();
      return json(null, 201);
    }
    if (rota === "rpc/reposicao_falha_recomprada") {
      perguntas++;
      igual(await r.json(), { p_pedido_ids: [501] }, "pergunta só pelo pedido clicado");
      return rpc();
    }
    if (r.method !== "GET") escritas.push(`${r.method} ${rota}`);
    if (rota === "pedido_compra_sugerido" && r.method === "GET") {
      const linha = { ...PEDIDO, ...pedido };
      return json((r.headers.get("accept") ?? "").includes("vnd.pgrst.object") ? linha : [linha]);
    }
    if (rota === "empresa_configuracao_custos") return json([{ modo_disparo_pedidos: "producao", email_notificacoes: "" }]);
    if (rota === "company_config") {
      return json([{ key: "reposicao_alerta_pedido_valor_minimo", value: "3000" }, { key: "reposicao_alerta_pedido_fornecedor_ilike", value: "%SAYERLACK%" }]);
    }
    if (rota === "pedido_compra_item") leuItens = true;
    return json([]);
  });
  const r = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/disparar-pedidos-aprovados`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
    body: JSON.stringify({ empresa: "OBEN", pedido_id: 501, ...extra }),
  }));
  return { corpo: await r.json(), status: r.status, leuItens, escritas, log, perguntas };
}
const travado = () => json([{ pedido_id: 501, bloqueado: true, pedidos_novos: [777], skus: ["7614"] }]);
const livre = () => json([{ pedido_id: 501, bloqueado: false, pedidos_novos: [], skus: [] }]);
const teste = (nome: string, fn: () => Promise<void> | void) =>
  Deno.test({ name: `falha recomprada: ${nome}`, fn, sanitizeOps: false, sanitizeResources: false });

teste("item já em pedido mais novo ⇒ nada é enviado nem escrito", async () => {
  const s = await clicar(travado);
  igual([s.status, s.leuItens, s.escritas], [200, false, []], "o disparo parou antes de ler itens, sem escrita");
  igual([s.corpo.recomprado_em_outro_pedido, s.corpo.pedidos_novos], [1, [777]], "a resposta aponta o pedido novo");
  igual([s.corpo.falhas, s.corpo.nao_disparados, s.corpo.disparados], [0, 0, 0], "não conta como falha nem como disparo");
  const res = (s.log.metadata as { resultados: { status_final: string; aviso: string }[] }).resultados[0];
  igual(res.status_final, "recomprado_em_outro_pedido", "desfecho no log");
  igual(res.aviso.includes("#777") && res.aviso.includes("7614"), true, "o log diz o pedido e o SKU");
});

teste("reenvio legítimo segue: o disparo chega aos itens", async () => {
  const s = await clicar(livre);
  igual([s.leuItens, s.perguntas, s.corpo.recomprado_em_outro_pedido], [true, 1, 0], "seguiu para o disparo");
});

teste("erro ou resposta sem o pedido ⇒ não dispara", async () => {
  for (const rpc of [() => json({ message: "boom" }, 500), () => json([]), () => json([{ pedido_id: 502, bloqueado: false }])]) {
    const s = await clicar(rpc);
    igual([s.leuItens, s.escritas, s.corpo.nao_disparados], [false, [], 1], "sem prova, não dispara e não escreve");
  }
});

teste("vem antes do mínimo de faturamento, que regravaria a linha", async () => {
  const s = await clicar(travado, { fornecedor_nome: "RENNER SAYERLACK S/A" });
  igual([s.escritas, s.corpo.falhas, s.corpo.recomprado_em_outro_pedido], [[], 0, 1], "sem PATCH do mínimo");
});

teste("pedido aprovado (não falhou) não passa pela pergunta", async () => {
  const s = await clicar(travado, { status: "aprovado_aguardando_disparo" });
  igual([s.perguntas, s.leuItens], [0, true], "fluxo normal intocado");
});

teste("lerRecompra só libera com a linha do próprio pedido", () => {
  igual(lerRecompra(1, [{ pedido_id: "1", bloqueado: false }]).tipo, "livre", "bigint como texto");
  igual(lerRecompra(1, null).tipo, "nao_conferido", "null");
  igual(lerRecompra(1, [{ pedido_id: 1 }]).tipo, "nao_conferido", "sem o campo");
  igual(lerRecompra(1, [{ pedido_id: 1, bloqueado: null }]).tipo, "nao_conferido", "campo nulo");
  igual(mensagemRecomprado([8, 9], ["A"]).startsWith("Já recomprado no pedido #8, #9 (SKU A)."), true, "mensagem");
});
