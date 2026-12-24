// Teste do HANDLER (a FIAÇÃO do index.ts): decisao.ts tem teste próprio, mas nada provava que o index.ts grava o que
// ela decide (revisão do Fable depois do #4788). A edge roda inteira, com `fetch` falso; a send-template é simulada.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/whatsapp-status-pedido/
import { ENV_TESTE, igual, instalarHarness, registrarCasosDeGate } from "../_shared/harness-handler_test.ts";
import { VERSAO } from "./versao.ts";

const h = instalarHarness({ ...ENV_TESTE, D360_BASE_URL: "https://d360-de-teste.invalid", D360_API_KEY: "chave-de-teste" });
// Import COMPUTADO de propósito (ver disparar-pedidos-aprovados/index_test.ts): o type-check é do edges:typecheck.
await import(new URL("./index.ts", import.meta.url).href);

registrarCasosDeGate("whatsapp-status-pedido", h, VERSAO);

const EVENTO = "00000000-0000-0000-0000-0000000000e1";
const TOKEN = "00000000-0000-0000-0000-0000000000f1";
const ENVIO = "POST /functions/v1/whatsapp-send-template";
const DESFECHO = "PATCH /rest/v1/whatsapp_status_pedido_eventos";
const REIVINDICA = "POST /rest/v1/rpc/whatsapp_status_pedido_reivindicar";

type Resposta = { status?: number; corpo: unknown };
type Saida = { rota: string; busca: URLSearchParams; corpo: unknown };

const candidato = {
  evento_id: EVENTO, reivindicacao_token: TOKEN, account: "oben", omie_pedido_id: 210, estado: "faturado",
  observado_em: "2026-12-21T12:00:00Z", status_atual: "faturado", idade_pedido_dias: 1, numero_pedido: "PV210",
  nome: "Ana", telefone: "+5537999990001",
};

/** Um ciclo da edge com UM candidato, e a send-template respondendo `envio` (que pode lançar: rede). */
async function ciclo(envio: () => Resposta) {
  const saidas: Saida[] = [];
  const erroReal = console.error;
  const rotas: Record<string, () => Resposta> = {
    "GET /rest/v1/whatsapp_status_pedido_config": () => ({ corpo: [{ ativo: true }] }),
    "GET /rest/v1/whatsapp_templates": () => ({ corpo: [{ ativo: true }] }),
    [REIVINDICA]: () => ({ corpo: [candidato] }),
    [DESFECHO]: () => ({ corpo: [{ id: EVENTO }] }),
    [ENVIO]: envio,
  };
  h.limpar();
  h.responderForaDoGate(async (r) => {
    const url = new URL(r.url);
    const rota = `${r.method} ${url.pathname}`;
    const texto = await r.text();
    saidas.push({ rota, busca: url.searchParams, corpo: texto ? JSON.parse(texto) : null });
    if (!rotas[rota]) throw new Error(`rota inesperada: ${rota}`);
    const { status = 200, corpo } = rotas[rota]();
    return new Response(JSON.stringify(corpo), { status, headers: { "content-type": "application/json" } });
  });
  console.error = () => {};
  try {
    const resp = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/whatsapp-status-pedido`, {
      method: "POST",
      headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
      body: "{}",
    }));
    const corpo = await resp.json();
    igual([resp.status, corpo.ok, corpo.dormente, corpo.candidatos], [200, true, false, 1], "o ciclo rodou com o candidato");
    const de = (rota: string) => saidas.filter((s) => s.rota === rota);
    igual(de(ENVIO).length, 1, "um pedido de envio por candidato");
    return { resumo: corpo.resumo, envio: de(ENVIO)[0], desfechos: de(DESFECHO) };
  } finally {
    console.error = erroReal;
  }
}

/** Todo PATCH só pode tocar a reivindicação DESTA execução. */
function confereFiltro(s: Saida) {
  igual([s.busca.get("id"), s.busca.get("reivindicacao_token"), s.busca.get("desfecho")],
    [`eq.${EVENTO}`, `eq.${TOKEN}`, "is.null"], "filtro do PATCH");
}

Deno.test("CONTROLE: enviado com recibo ⇒ grava 'enviado' e o wa_message_id do provedor", async () => {
  const r = await ciclo(() => ({ corpo: { ok: true, wa_message_id: "wamid.TESTE", conversationId: "c" } }));
  igual(r.envio.corpo, { templateNome: "colacor_status_pedido", phoneE164: "+5537999990001",
    dedupeKey: "status_pedido:oben:210:faturado", bodyParams: ["Ana", "PV210", "foi faturado"], origem: "status_pedido" }, "pedido de envio");
  igual(r.desfechos.length, 1, "um desfecho");
  confereFiltro(r.desfechos[0]);
  const d = r.desfechos[0].corpo as Record<string, unknown>;
  igual([d.desfecho, d.wa_message_id, r.resumo], ["enviado", "wamid.TESTE", { "enviado:ok": 1 }], "desfecho");
});

Deno.test("500 com nada_reservado ⇒ nenhum desfecho: solta a reivindicação e o próximo ciclo tenta de novo", async () => {
  const r = await ciclo(() => ({ status: 500, corpo: { error: "falha ao ler template", nada_reservado: true } }));
  igual(r.desfechos.map((s) => s.corpo), [{ reivindicado_em: null, reivindicacao_token: null }], "só solta a reivindicação");
  confereFiltro(r.desfechos[0]);
  igual(r.resumo, { "liberado:antes_da_reserva": 1 }, "resumo");
});

Deno.test("o MESMO 500 sem a marca ⇒ terminal 'falhou', sem reenvio", async () => {
  const r = await ciclo(() => ({ status: 500, corpo: { error: "falha ao ler template" } }));
  igual(r.desfechos.map((s) => (s.corpo as Record<string, unknown>).desfecho), ["falhou"], "desfecho terminal");
});

Deno.test("send-template sem resposta (rede) ⇒ não toca a linha: a reivindicação expira sozinha", async () => {
  const r = await ciclo(() => { throw new Error("conexão caiu"); });
  igual([r.desfechos.length, r.resumo], [0, { "mantido:sem_resposta_do_envio": 1 }], "nada gravado");
});

// Sem recibo do provedor não existe "enviado", venha a resposta como vier.
for (const [nome, resposta, desfecho] of [
  ["200 ok sem wa_message_id", { corpo: { ok: true } }, "falhou"],
  ["200 ok com wa_message_id vazio", { corpo: { ok: true, wa_message_id: "" } }, "falhou"],
  ["200 ok com wa_message_id que não é texto", { corpo: { ok: true, wa_message_id: 1 } }, "falhou"],
  ["200 com id mas sem ok", { corpo: { wa_message_id: "wamid.X" } }, "falhou"],
  ["200 com corpo nulo", { corpo: null }, "falhou"],
  ["409 duplicate de um envio 'sent'", { status: 409, corpo: { error: "duplicate", existing: { id: EVENTO, status: "sent" } } }, "duplicata"],
  ["502 send_incerto", { status: 502, corpo: { error: "send_incerto", detail: { error: {} } } }, "falhou"],
  ["502 send_failed", { status: 502, corpo: { error: "send_failed", detail: { error: { code: 131008 } } } }, "falhou"],
  ["500 que ainda traz um id", { status: 500, corpo: { ok: true, wa_message_id: "wamid.X" } }, "falhou"],
] as Array<[string, Resposta, string]>) {
  Deno.test(`sem recibo não há 'enviado': ${nome} ⇒ ${desfecho}`, async () => {
    const r = await ciclo(() => resposta);
    igual(r.desfechos.map((s) => {
      const d = s.corpo as Record<string, unknown>;
      return [d.desfecho, d.wa_message_id];
    }), [[desfecho, null]], "desfecho gravado");
  });
}
