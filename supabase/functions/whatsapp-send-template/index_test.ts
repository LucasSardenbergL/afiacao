// Teste do HANDLER (a FIAÇÃO do index.ts): os módulos puros (virada.ts, vinculo.ts, recusa.ts) têm teste próprio, mas
// apagar a chamada deles no index.ts deixava tudo verde (revisão do Fable, 2026-12-23). Aqui a edge roda inteira, com
// `fetch` e relógio falsos: o que sai para o banco e para o provedor é o que se confere.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/whatsapp-send-template/
import { ENV_TESTE, igual, instalarHarness, registrarCasosDeGate } from "../_shared/harness-handler_test.ts";
import { VERSAO } from "./versao.ts";

const D360 = "https://d360-de-teste.invalid";
const h = instalarHarness({ ...ENV_TESTE, D360_BASE_URL: D360, D360_API_KEY: "chave-de-teste" });
// Import COMPUTADO de propósito (ver disparar-pedidos-aprovados/index_test.ts): o type-check é do edges:typecheck.
await import(new URL("./index.ts", import.meta.url).href);

registrarCasosDeGate("whatsapp-send-template", h, VERSAO);

const CONV = "00000000-0000-0000-0000-0000000000c0";
const CLIENTE = "00000000-0000-0000-0000-0000000000c1";
const OPERADOR = "00000000-0000-0000-0000-0000000000a1";
const SEND = "00000000-0000-0000-0000-0000000000d1";
const TOKEN = "00000000-0000-0000-0000-0000000000e1";
const ANTES = Date.parse("2026-12-21T02:59:59.900Z"); // 23:59:59.900 SP do dia 20
const DEPOIS = Date.parse("2026-12-21T03:00:00.100Z"); // 00:00:00.100 SP do dia 21

type Resposta = { status?: number; corpo: unknown };
type Saida = { rota: string; busca: URLSearchParams; corpo: unknown };
type Cenario = {
  origem?: string;
  /** Respostas por rota ('MÉTODO caminho'): sobrepõem o caminho feliz; função recebe a nª chamada (1, 2, …). */
  rotas?: Record<string, (n: number) => Resposta>;
  /** Instante de SP depois da resposta da reserva (default: o dia não vira). */
  depoisDaReserva?: number;
};

const RESERVA = "POST /rest/v1/rpc/whatsapp_template_reservar";
const VINCULO = "POST /rest/v1/rpc/whatsapp_cliente_do_telefone";
const CARTEIRA = "GET /rest/v1/carteira_assignments";
const CONVERSA_LE = "GET /rest/v1/whatsapp_conversations";
const CONVERSA_CRIA = "POST /rest/v1/whatsapp_conversations";
const FINALIZA = "PATCH /rest/v1/whatsapp_template_sends";
const PROVEDOR = "POST /messages";
const FALHA: Resposta = { status: 400, corpo: { code: "XX000", message: "falha simulada" } };

const linhaConversa = { id: CONV, phone_key: "37999990001", opt_in_status: "desconhecido" };
const reserva = (resultado: string) =>
  [{ resultado, send_id: resultado === "reservado" ? SEND : null, status_existente: null, claim_token: resultado === "reservado" ? TOKEN : null }];
const FELIZ: Record<string, (n: number) => Resposta> = {
  "GET /rest/v1/whatsapp_templates": () => ({ corpo: [{ nome: "tpl", categoria: "marketing", idioma: "pt_BR", corpo_referencia: "Oi {{1}}", num_body_params: 1, ativo: true }] }),
  [CONVERSA_LE]: () => ({ corpo: [] }),
  [VINCULO]: () => ({ corpo: CLIENTE }),
  [CARTEIRA]: () => ({ corpo: [{ owner_user_id: OPERADOR }] }),
  [CONVERSA_CRIA]: () => ({ status: 201, corpo: linhaConversa }),
  [RESERVA]: () => ({ corpo: reserva("reservado") }),
  [FINALIZA]: () => ({ corpo: [{ id: SEND }] }),
  [PROVEDOR]: () => ({ corpo: { messages: [{ id: "wamid.TESTE" }] } }),
  "POST /rest/v1/whatsapp_messages": () => ({ status: 201, corpo: null }),
  "PATCH /rest/v1/whatsapp_conversations": () => ({ corpo: null }),
};

/** Roda a edge num cenário e devolve a resposta, tudo que saiu (fora do gate) e o que foi para o log de erro. */
async function rodar(c: Cenario = {}) {
  const DateReal = globalThis.Date;
  const erroReal = console.error;
  let agora = ANTES;
  const saidas: Saida[] = [];
  const logs: string[] = [];
  const rotas = { ...FELIZ, ...c.rotas };
  h.limpar();
  h.responderForaDoGate(async (r) => {
    const url = new URL(r.url);
    const rota = `${r.method} ${url.pathname}`;
    const texto = await r.text();
    saidas.push({ rota, busca: url.searchParams, corpo: texto ? JSON.parse(texto) : null });
    const responder = rotas[rota];
    if (!responder) throw new Error(`rota inesperada: ${rota}`);
    const { status = 200, corpo } = responder(saidas.filter((s) => s.rota === rota).length);
    if (rota === RESERVA && c.depoisDaReserva !== undefined) agora = c.depoisDaReserva;
    return new Response(corpo === null ? null : JSON.stringify(corpo), { status, headers: { "content-type": "application/json" } });
  });
  globalThis.Date = class extends DateReal {
    // deno-lint-ignore no-explicit-any
    constructor(...a: any[]) { super(...((a.length === 0 ? [agora] : a) as [number])); }
    static override now() { return agora; }
  } as DateConstructor;
  console.error = (...a: unknown[]) => { logs.push(a.map((x) => typeof x === "string" ? x : JSON.stringify(x)).join(" ")); };
  try {
    const resp = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/whatsapp-send-template`, {
      method: "POST",
      headers: { "content-type": "application/json", Authorization: `Bearer ${ENV_TESTE.SUPABASE_SERVICE_ROLE_KEY}` },
      body: JSON.stringify({ templateNome: "tpl", phoneE164: "(37) 99999-0001", dedupeKey: "k1", bodyParams: ["Ana"], origem: c.origem ?? "proposta" }),
    }));
    const corpo = await resp.json();
    return { status: resp.status, corpo, saidas, logs, de: (rota: string) => saidas.filter((s) => s.rota === rota) };
  } finally {
    globalThis.Date = DateReal;
    console.error = erroReal;
  }
}

Deno.test("CONTROLE: mesmo dia ⇒ UM POST ao provedor, e o envio é gravado como sent", async () => {
  const r = await rodar();
  igual([r.status, r.corpo.ok, r.corpo.wa_message_id, r.corpo.persisted], [200, true, "wamid.TESTE", true], "resposta");
  igual(r.de(PROVEDOR).length, 1, "uma reserva = um POST");
  igual(r.de(FINALIZA).map((s) => s.corpo), [{ status: "sent", wa_message_id: "wamid.TESTE", erro: null }], "finalização");
  igual(r.logs, [], "nada no log de erro");
});

Deno.test("proposta: o dia vira entre a reserva e o POST ⇒ nada sai, e a reserva é liberada com retry_seguro", async () => {
  const r = await rodar({ depoisDaReserva: DEPOIS });
  igual([r.status, r.corpo.error, r.corpo.motivo, r.corpo.reserva_liberada], [409, "vaga_recusada", "data_divergente", true], "resposta");
  igual(r.de(RESERVA).length, 1, "a conferência vem DEPOIS da reserva");
  igual(r.de(PROVEDOR).length, 0, "nenhum POST ao provedor");
  const fim = r.de(FINALIZA);
  igual(fim.map((s) => s.corpo), [{ status: "failed", retry_seguro: true,
    erro: "nao_enviado: virada do dia SP entre a reserva e o POST" }], "campos da finalização");
  // só a tentativa DESTA reserva: id + token + 'queued'
  igual([fim[0].busca.get("id"), fim[0].busca.get("tentativa_id"), fim[0].busca.get("status")],
    [`eq.${SEND}`, `eq.${TOKEN}`, "eq.queued"], "filtro da finalização");
});

Deno.test("status_pedido não tem dia: a mesma virada não barra o POST", async () => {
  const r = await rodar({ origem: "status_pedido", depoisDaReserva: DEPOIS });
  igual([r.status, r.de(PROVEDOR).length], [200, 1], "envio");
});

Deno.test("virada com a liberação falhando 1×: a 2ª tentativa libera a reserva", async () => {
  const r = await rodar({ depoisDaReserva: DEPOIS, rotas: { [FINALIZA]: (n) => n === 1 ? FALHA : { corpo: [{ id: SEND }] } } });
  igual([r.status, r.corpo.reserva_liberada, r.de(FINALIZA).length, r.de(PROVEDOR).length], [409, true, 2, 0], "libera na 2ª");
});

Deno.test("virada com a liberação falhando sempre: segue recusa provada, mas a resposta DIZ que a reserva ficou presa", async () => {
  for (const falha of [FALHA, { corpo: [] }]) { // erro do banco e 0 linhas
    const r = await rodar({ depoisDaReserva: DEPOIS, rotas: { [FINALIZA]: () => falha } });
    igual([r.status, r.corpo.error, r.corpo.motivo, r.corpo.reserva_liberada], [409, "vaga_recusada", "data_divergente", false], "resposta");
    igual([r.de(FINALIZA).length, r.de(PROVEDOR).length], [2, 0], "duas tentativas, nenhum POST");
    igual(/reserva/.test(r.corpo.detail) && /24/.test(r.corpo.detail), true, `detail avisa do bloqueio: ${r.corpo.detail}`);
    igual(r.logs.some((l) => l.includes("reserva presa") && l.includes(SEND)), true, "log com o id da linha presa");
  }
});

Deno.test("reserva 'virada_do_dia' ⇒ 429 virada_do_dia, sem finalizar nem postar", async () => {
  const r = await rodar({ origem: "status_pedido", rotas: { [RESERVA]: () => ({ corpo: reserva("virada_do_dia") }) } });
  igual([r.status, r.corpo.error], [429, "virada_do_dia"], "resposta");
  igual([r.de(FINALIZA).length, r.de(PROVEDOR).length], [0, 0], "nada reservado, nada enviado");
});

Deno.test("vínculo: a RPC certa recebe a CHAVE da conversa, e a conversa nasce com cliente e operador", async () => {
  const r = await rodar();
  igual(r.de(VINCULO).map((s) => s.corpo), [{ p_chave: "37999990001" }], "p_chave = phone_key, nunca o telefone cru nem o +55");
  igual(r.de(CARTEIRA).map((s) => s.busca.get("customer_user_id")), [`eq.${CLIENTE}`], "carteira do cliente vinculado");
  igual(r.de(CONVERSA_CRIA).map((s) => s.corpo), [{ phone_key: "37999990001", phone_e164: "+5537999990001",
    customer_user_id: CLIENTE, assigned_operator_id: OPERADOR, status: "aberta" }], "conversa criada");
});

Deno.test("vínculo: sem titular ⇒ conversa sem cliente e sem consulta à carteira", async () => {
  const r = await rodar({ rotas: { [VINCULO]: () => ({ corpo: null }) } });
  const criada = r.de(CONVERSA_CRIA)[0].corpo as Record<string, unknown>;
  igual([criada.customer_user_id, criada.assigned_operator_id, r.de(CARTEIRA).length], [null, null, 0], "sem vínculo");
});

Deno.test("cliente sem carteira (0 linhas) é ausência, não falha: a conversa nasce sem operador", async () => {
  const r = await rodar({ rotas: { [CARTEIRA]: () => ({ corpo: [] }) } });
  const criada = r.de(CONVERSA_CRIA)[0].corpo as Record<string, unknown>;
  igual([r.status, criada.customer_user_id, criada.assigned_operator_id], [200, CLIENTE, null], "conversa");
});

// Falha de leitura ANTES da reserva: 500, com o porquê no log, e nada criado, reservado ou enviado.
for (const [nome, rota, erro] of [
  ["vínculo", VINCULO, "falha ao vincular cliente"],
  ["carteira", CARTEIRA, "falha ao ler carteira"],
] as const) {
  Deno.test(`falha ao ler ${nome} ⇒ 500 com log, sem criar conversa, reservar nem postar`, async () => {
    const r = await rodar({ rotas: { [rota]: () => FALHA } });
    igual([r.status, r.corpo.error], [500, erro], "resposta");
    igual([r.de(CONVERSA_CRIA).length, r.de(RESERVA).length, r.de(PROVEDOR).length], [0, 0, 0], "nenhum efeito");
    igual(r.logs.some((l) => l.includes("XX000")), true, `o código do erro vai para o log: ${JSON.stringify(r.logs)}`);
  });
}

Deno.test("corrida com o inbound (23505): relê a conversa dele e segue", async () => {
  const r = await rodar({ rotas: {
    [CONVERSA_CRIA]: () => ({ status: 409, corpo: { code: "23505", message: "duplicada" } }),
    [CONVERSA_LE]: (n) => ({ corpo: n === 2 ? [linhaConversa] : [] }),
  } });
  igual([r.status, r.corpo.conversationId, r.de(PROVEDOR).length], [200, CONV, 1], "envio na conversa do inbound");
});

Deno.test("corrida com o inbound e a releitura falha ⇒ 500 com log da releitura, sem reservar", async () => {
  const r = await rodar({ rotas: {
    [CONVERSA_CRIA]: () => ({ status: 409, corpo: { code: "23505", message: "duplicada" } }),
    [CONVERSA_LE]: (n) => n === 1 ? { corpo: [] } : FALHA,
  } });
  igual([r.status, r.corpo.error, r.de(RESERVA).length], [500, "falha ao reler conversa", 0], "resposta");
  igual(r.logs.some((l) => l.includes("XX000")), true, `log: ${JSON.stringify(r.logs)}`);
});

Deno.test("criação da conversa falha (≠ 23505) ⇒ 500 com log, sem reler nem reservar", async () => {
  const r = await rodar({ rotas: { [CONVERSA_CRIA]: () => FALHA } });
  igual([r.status, r.corpo.error, r.de(CONVERSA_LE).length, r.de(RESERVA).length], [500, "falha ao criar conversa", 1, 0], "resposta");
  igual(r.logs.some((l) => l.includes("XX000")), true, `log: ${JSON.stringify(r.logs)}`);
});
