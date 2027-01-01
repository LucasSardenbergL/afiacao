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
  /** Campos que sobrepõem o corpo do pedido. */
  pedido?: Record<string, unknown>;
  /** Respostas por rota ('MÉTODO caminho'): sobrepõem o caminho feliz; função recebe a nª chamada (1, 2, …). */
  rotas?: Record<string, (n: number) => Resposta>;
  /** Instante de SP depois da resposta da reserva (default: o dia não vira). */
  depoisDaReserva?: number;
  /** Instante de SP depois da resposta do veto. */
  depoisDoVeto?: number;
  /** O provedor falso rejeita quando o sinal do pedido venceu. */
  respeitaSinal?: boolean;
  /** Rota que respeita o sinal (default: o provedor). */
  sinalEm?: string;
};

const RESERVA = "POST /rest/v1/rpc/whatsapp_template_reservar";
const VINCULO = "POST /rest/v1/rpc/whatsapp_cliente_do_telefone";
const CARTEIRA = "GET /rest/v1/carteira_assignments";
const CONVERSA_LE = "GET /rest/v1/whatsapp_conversations";
const CONVERSA_CRIA = "POST /rest/v1/whatsapp_conversations";
const FINALIZA = "PATCH /rest/v1/whatsapp_template_sends";
const LINHA_ENVIO = "GET /rest/v1/whatsapp_template_sends";
const TEMPLATE = "GET /rest/v1/whatsapp_templates";
const PROVEDOR = "POST /messages";
const VETO = "POST /rest/v1/rpc/whatsapp_envio_veto";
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
  [VETO]: () => ({ corpo: "livre" }),
  [FINALIZA]: () => ({ corpo: [{ id: SEND }] }),
  [LINHA_ENVIO]: () => ({ corpo: [{ status: "queued", retry_seguro: false, tentativa_id: TOKEN }] }),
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
  const redirects: string[] = [];
  const rotas = { ...FELIZ, ...c.rotas };
  h.limpar();
  h.responderForaDoGate(async (r) => {
    const url = new URL(r.url);
    const rota = `${r.method} ${url.pathname}`;
    if (rota === PROVEDOR) redirects.push(r.redirect);
    const texto = await r.text();
    saidas.push({ rota, busca: url.searchParams, corpo: texto ? JSON.parse(texto) : null });
    if (rota === (c.sinalEm ?? PROVEDOR) && c.respeitaSinal) r.signal.throwIfAborted();
    const responder = rotas[rota];
    if (!responder) throw new Error(`rota inesperada: ${rota}`);
    const { status = 200, corpo } = responder(saidas.filter((s) => s.rota === rota).length);
    if (rota === RESERVA && c.depoisDaReserva !== undefined) agora = c.depoisDaReserva;
    if (rota === VETO && c.depoisDoVeto !== undefined && texto.includes("p_envio")) agora = c.depoisDoVeto;
    return new Response(corpo === null ? null : JSON.stringify(corpo), { status, headers: { "content-type": "application/json" } });
  });
  globalThis.Date = class extends DateReal {
    constructor(...a: unknown[]) { super(...((a.length === 0 ? [agora] : a) as [number])); }
    static override now() { return agora; }
  } as DateConstructor;
  console.error = (...a: unknown[]) => { logs.push(a.map((x) => typeof x === "string" ? x : JSON.stringify(x)).join(" ")); };
  try {
    const resp = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/whatsapp-send-template`, {
      method: "POST",
      headers: { "content-type": "application/json", Authorization: `Bearer ${ENV_TESTE.SUPABASE_SERVICE_ROLE_KEY}` },
      body: JSON.stringify({ templateNome: "tpl", phoneE164: "(37) 99999-0001", dedupeKey: "k1", bodyParams: ["Ana"], origem: c.origem ?? "proposta", ...c.pedido }),
    }));
    const corpo = await resp.json();
    return { status: resp.status, corpo, saidas, logs, redirects, de: (rota: string) => saidas.filter((s) => s.rota === rota) };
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
  const naoEnviado = { status: "failed", retry_seguro: true, erro: "nao_enviado: virada do dia SP entre a reserva e o POST" };
  igual(r.de(FINALIZA).map((s) => s.corpo), [naoEnviado, naoEnviado], "as duas liberam com retry_seguro");
});

Deno.test("virada com a liberação falhando sempre: segue recusa provada, mas a resposta DIZ que a reserva ficou presa", async () => {
  for (const falha of [FALHA, { corpo: [] }]) { // erro do banco e 0 linhas
    const r = await rodar({ depoisDaReserva: DEPOIS, rotas: { [FINALIZA]: () => falha } });
    igual([r.status, r.corpo.error, r.corpo.motivo, r.corpo.reserva_liberada], [409, "vaga_recusada", "data_divergente", false], "resposta");
    igual([r.de(FINALIZA).length, r.de(PROVEDOR).length], [2, 0], "duas tentativas, nenhum POST");
    igual(/reserva ficou presa/.test(r.corpo.detail) && /até alguém liberar/.test(r.corpo.detail), true, `detail avisa do bloqueio: ${r.corpo.detail}`);
    igual(r.logs.some((l) => l.includes("reserva presa") && l.includes(SEND)), true, "log com o id da linha presa");
  }
});

Deno.test("a liberação GRAVOU e só a resposta se perdeu ⇒ relê a linha e não declara reserva presa", async () => {
  for (const [linha, liberada] of [
    [{ status: "failed", retry_seguro: true, tentativa_id: TOKEN }, true], // a 1ª finalização valeu
    [{ status: "queued", retry_seguro: false, tentativa_id: OPERADOR }, true], // outra tentativa já a reivindicou
    [{ status: "failed", retry_seguro: false, tentativa_id: TOKEN }, false], // failed SEM retry_seguro continua bloqueada
    [{ status: "queued", retry_seguro: false, tentativa_id: TOKEN }, false],
  ] as const) {
    const r = await rodar({ depoisDaReserva: DEPOIS, rotas: {
      [FINALIZA]: (n) => n === 1 ? FALHA : { corpo: [] }, [LINHA_ENVIO]: () => ({ corpo: [linha] }) } });
    igual([r.status, r.corpo.reserva_liberada, r.de(PROVEDOR).length], [409, liberada, 0], JSON.stringify(linha));
    igual(r.de(LINHA_ENVIO).map((s) => s.busca.get("id")), [`eq.${SEND}`], "relê a linha DESTE envio");
    igual(r.logs.some((l) => l.includes("reserva presa")), !liberada, "log de reserva presa");
  }
});

Deno.test("a releitura também falha ⇒ na dúvida, reserva presa", async () => {
  const r = await rodar({ depoisDaReserva: DEPOIS, rotas: { [FINALIZA]: () => FALHA, [LINHA_ENVIO]: () => FALHA } });
  igual([r.status, r.corpo.reserva_liberada], [409, false], "resposta");
});

// PARAR que chega entre a reserva e o POST: o banco é consultado de novo, colado no POST, pela linha DESTE envio.
Deno.test("o veto é conferido DEPOIS da reserva e é a última ida ao banco antes do POST", async () => {
  const r = await rodar();
  igual(r.de(VETO).map((s) => s.corpo), [{ p_conversa: CONV }, { p_conversa: CONV, p_envio: SEND }], "sondagem antes da reserva, veto depois");
  const rotas = r.saidas.map((s) => s.rota);
  igual(rotas.slice(rotas.indexOf(RESERVA), rotas.indexOf(PROVEDOR) + 1), [RESERVA, VETO, PROVEDOR], "ordem");
});

for (const origem of ["proposta", "status_pedido", "manual", "rota"]) {
  for (const motivo of ["opt_out", "opt_out_cliente", "parada_sem_fato", "parada_sem_telefone", "sem_consentimento_ofertas"]) {
    Deno.test(`${origem}: ${motivo} entre a reserva e o POST ⇒ nada sai e a reserva volta com retry_seguro`, async () => {
      const r = await rodar({ origem, rotas: { [VETO]: (n) => ({ corpo: n === 1 ? "livre" : motivo }) } });
      igual([r.status, r.corpo.error, r.corpo.motivo, r.corpo.reserva_liberada, r.corpo.nada_reservado],
        [409, motivo === "opt_out" ? "opt_out" : "vaga_recusada", motivo, true, undefined], "resposta");
      if (motivo.startsWith("sem_consentimento")) {
        // o texto da tela para este motivo manda registrar a autorização: errado para quem pode ter acabado de pedir PARAR
        igual(/pode ter pedido PARAR/.test(r.corpo.detail), true, `detail: ${r.corpo.detail}`);
      } else if (motivo !== "opt_out") igual(r.corpo.detail, undefined, "sem detail: a tela usa o texto dela para o motivo");
      igual(r.de(PROVEDOR).length, 0, "nenhum POST ao provedor");
      const fim = r.de(FINALIZA);
      igual(fim.map((s) => s.corpo), [{ status: "failed", retry_seguro: true, erro: `nao_enviado: ${motivo} entre a reserva e o POST` }], "finalização");
      igual([fim[0].busca.get("id"), fim[0].busca.get("tentativa_id"), fim[0].busca.get("status")],
        [`eq.${SEND}`, `eq.${TOKEN}`, "eq.queued"], "só a tentativa desta reserva");
    });
  }
}

// Só o texto 'livre' autoriza: ausência de resposta não é permissão.
for (const [nome, resposta] of [
  ["erro do banco", FALHA],
  ["função ainda não aplicada", { status: 404, corpo: { code: "PGRST202", message: "sem função" } }],
  ["nulo", { corpo: null }],
  ["lista vazia", { corpo: [] }],
  ["vazio", { corpo: "" }],
  ["true", { corpo: true }],
] as Array<[string, Resposta]>) {
  Deno.test(`veto não conferido (${nome}) ⇒ nada sai, reserva liberada, com log`, async () => {
    const r = await rodar({ rotas: { [VETO]: (n) => n === 1 ? { corpo: "livre" } : resposta } });
    igual([r.status, r.corpo.error, r.corpo.motivo, r.corpo.reserva_liberada], [500, "falha ao conferir PARAR", undefined, undefined], "resposta");
    igual(r.corpo.nada_reservado, true, "reserva desfeita: o motor conta a falha e o aviso tenta de novo");
    igual([r.de(PROVEDOR).length, r.de(FINALIZA).length], [0, 1], "sem POST, liberada");
    igual(r.logs.some((l) => l.includes("PARAR não conferido")), true, `log: ${JSON.stringify(r.logs)}`);
  });
}

Deno.test("não conferido e a reserva NÃO confirmada como desfeita ⇒ nunca afirma nada_reservado", async () => {
  for (const linha of [
    { status: "queued", retry_seguro: false, tentativa_id: TOKEN }, // presa
    { status: "sent", retry_seguro: false, tentativa_id: OPERADOR }, // outra tentativa reivindicou e já enviou
  ]) {
    const r = await rodar({ rotas: { [VETO]: (n) => n === 1 ? { corpo: "livre" } : FALHA, [FINALIZA]: () => ({ corpo: [] }), [LINHA_ENVIO]: () => ({ corpo: [linha] }) } });
    igual([r.status, r.corpo.error, r.corpo.motivo, r.corpo.nada_reservado, r.de(PROVEDOR).length], [409, "vaga_recusada", "parar_nao_conferido", undefined, 0], JSON.stringify(linha));
  }
});

Deno.test("PARAR visto na sondagem ⇒ 409 opt_out sem reservar (a reserva diria 'falta de aceite')", async () => {
  const r = await rodar({ rotas: { [VETO]: () => ({ corpo: "opt_out" }) } });
  igual([r.status, r.corpo.error, r.de(RESERVA).length, r.de(PROVEDOR).length], [409, "opt_out", 0, 0], "resposta");
});

Deno.test("veto com a liberação falhando sempre ⇒ recusa, e a resposta DIZ que a reserva ficou presa", async () => {
  const r = await rodar({ rotas: { [VETO]: (n) => ({ corpo: n === 1 ? "livre" : "opt_out" }), [FINALIZA]: () => FALHA } });
  igual([r.status, r.corpo.motivo, r.corpo.reserva_liberada, r.de(FINALIZA).length, r.de(PROVEDOR).length], [409, "opt_out", false, 2, 0], "resposta");
  igual(/reserva ficou presa/.test(r.corpo.detail), true, `detail: ${r.corpo.detail}`);
  igual(r.logs.some((l) => l.includes("reserva presa") && l.includes(SEND)), true, "log com o id da linha");
});

// Banco sem responder ao veto (ou migration não aplicada): cada reserva gastaria 1 unidade do teto diário e o motor seguiria.
Deno.test("veto fora do ar ⇒ 500 nada_reservado ANTES da reserva, sem gastar o teto", async () => {
  const r = await rodar({ rotas: { [VETO]: () => FALHA } });
  igual([r.status, r.corpo.error, r.corpo.nada_reservado], [500, "falha ao conferir PARAR", true], "resposta");
  igual([r.de(RESERVA).length, r.de(FINALIZA).length, r.de(PROVEDOR).length], [0, 0, 0], "nenhum efeito");
  igual(r.logs.some((l) => l.includes("PARAR não conferido") && l.includes("XX000")), true, `log: ${JSON.stringify(r.logs)}`);
});

Deno.test("banco mudo no veto: o prazo está ligado à RPC (antes da reserva)", async () => {
  const real = AbortSignal.timeout;
  AbortSignal.timeout = () => AbortSignal.abort(new DOMException("Signal timed out.", "TimeoutError"));
  try {
    const r = await rodar({ respeitaSinal: true, sinalEm: VETO });
    igual([r.status, r.corpo.nada_reservado, r.de(PROVEDOR).length], [500, true, 0], "resposta");
  } finally { AbortSignal.timeout = real; }
});

Deno.test("banco mudo no veto DEPOIS da reserva: vence o prazo e a reserva é liberada", async () => {
  const real = AbortSignal.timeout;
  let n = 0; // 1º sinal = sondagem (vale); 2º = veto (já vencido)
  AbortSignal.timeout = (ms: number) => ++n === 2 ? AbortSignal.abort(new DOMException("Signal timed out.", "TimeoutError")) : real.call(AbortSignal, ms);
  try {
    const r = await rodar({ respeitaSinal: true, sinalEm: VETO });
    igual([r.status, r.corpo.nada_reservado, r.de(FINALIZA).length, r.de(RESERVA).length, r.de(PROVEDOR).length], [500, true, 1, 1, 0], "resposta");
  } finally { AbortSignal.timeout = real; }
});

Deno.test("o dia vira DURANTE a conferência do veto ⇒ a virada ainda barra", async () => {
  const r = await rodar({ depoisDoVeto: DEPOIS });
  igual([r.status, r.corpo.motivo, r.de(PROVEDOR).length], [409, "data_divergente", 0], "resposta");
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

// Falha de leitura ANTES da reserva: 500 com `nada_reservado`, o porquê no log, e nada criado, reservado ou enviado.
for (const [nome, rota, erro] of [
  ["template", TEMPLATE, "falha ao ler template"],
  ["conversa", CONVERSA_LE, "falha ao ler conversa"],
  ["vínculo", VINCULO, "falha ao vincular cliente"],
  ["carteira", CARTEIRA, "falha ao ler carteira"],
] as const) {
  Deno.test(`falha ao ler ${nome} ⇒ 500 com log, sem criar conversa, reservar nem postar`, async () => {
    const r = await rodar({ rotas: { [rota]: () => FALHA } });
    igual([r.status, r.corpo.error, r.corpo.nada_reservado], [500, erro, true], "resposta");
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
  igual([r.status, r.corpo.error, r.corpo.nada_reservado, r.de(RESERVA).length], [500, "falha ao reler conversa", true, 0], "resposta");
  igual(r.logs.some((l) => l.includes("XX000")), true, `log: ${JSON.stringify(r.logs)}`);
});

Deno.test("criação da conversa falha (≠ 23505) ⇒ 500 com log, sem reler nem reservar", async () => {
  const r = await rodar({ rotas: { [CONVERSA_CRIA]: () => FALHA } });
  igual([r.status, r.corpo.error, r.corpo.nada_reservado, r.de(CONVERSA_LE).length, r.de(RESERVA).length],
    [500, "falha ao criar conversa", true, 1, 0], "resposta");
  igual(r.logs.some((l) => l.includes("XX000")), true, `log: ${JSON.stringify(r.logs)}`);
});

Deno.test("falha ao conferir o opt-out ⇒ 500 com nada_reservado, sem reservar nem postar", async () => {
  const r = await rodar({ rotas: { [CONVERSA_LE]: (n) => n === 1 ? { corpo: [linhaConversa] } : FALHA } });
  igual([r.status, r.corpo.error, r.corpo.nada_reservado], [500, "falha ao conferir opt-out", true], "resposta");
  igual([r.de(RESERVA).length, r.de(PROVEDOR).length], [0, 0], "nenhum efeito");
});

Deno.test("conversationId: erro de leitura ⇒ 500 com nada_reservado; conversa inexistente ⇒ 404 sem a marca", async () => {
  const erro = await rodar({ pedido: { conversationId: CONV }, rotas: { [CONVERSA_LE]: () => FALHA } });
  igual([erro.status, erro.corpo.error, erro.corpo.nada_reservado], [500, "falha ao ler conversa", true], "erro");
  const nada = await rodar({ pedido: { conversationId: CONV } });
  igual([nada.status, nada.corpo.error, nada.corpo.nada_reservado], [404, "conversa não encontrada", undefined], "ausente");
});

// A marca é PROVA: a partir da chamada da reserva ninguém pode mais afirmar que nada foi reservado.
for (const [nome, rotas, status] of [
  ["reserva com erro", { [RESERVA]: () => FALHA }, 500],
  ["reserva sem linha", { [RESERVA]: () => ({ corpo: [] }) }, 500],
  ["reserva com resultado desconhecido", { [RESERVA]: () => ({ corpo: reserva("coisa_nova") }) }, 500],
  ["provedor 500", { [PROVEDOR]: () => ({ status: 500, corpo: {} }) }, 502],
] as const) {
  Deno.test(`${nome} ⇒ ${status} SEM nada_reservado`, async () => {
    const r = await rodar({ rotas });
    igual([r.status, r.corpo.nada_reservado], [status, undefined], "resposta");
  });
}

Deno.test("template inexistente (0 linhas) é ausência, não falha: 404 sem nada_reservado", async () => {
  const r = await rodar({ rotas: { [TEMPLATE]: () => ({ corpo: [] }) } });
  igual([r.status, r.corpo.error, r.corpo.nada_reservado, r.de(RESERVA).length], [404, "template não encontrado", undefined, 0], "resposta");
});

// Depois do POST: `retry_seguro: true` autoriza OUTRO envio pago com a mesma dedupe_key. Só a recusa PROVADA pode.
for (const [nome, resposta, esperado, erroGravado] of [
  ["rede cai", () => { throw new Error("conexão caiu"); }, [502, "send_incerto", false], /^incerto: /],
  ["5xx, mesmo com código da allowlist", () => ({ status: 500, corpo: { error: { code: 131008 } } }), [502, "send_incerto", false], /^HTTP 500 /],
  ["4xx com código desconhecido", () => ({ status: 400, corpo: { error: { code: 999999 } } }), [502, "send_incerto", false], /^HTTP 400 /],
  ["4xx com recusa da allowlist", () => ({ status: 400, corpo: { error: { code: 131008 } } }), [502, "send_failed", true], /^HTTP 400 /],
  ["2xx sem id de mensagem", () => ({ corpo: {} }), [502, "send_incerto", false], /^incerto: 2xx sem id/],
  ["2xx com id em branco", () => ({ corpo: { messages: [{ id: "  " }] } }), [502, "send_incerto", false], /^incerto: 2xx sem id/],
] as Array<[string, () => Resposta, [number, string, boolean], RegExp]>) {
  Deno.test(`provedor: ${nome} ⇒ ${esperado[1]}, retry_seguro=${esperado[2]}, nada gravado como enviado`, async () => {
    const r = await rodar({ rotas: { [PROVEDOR]: resposta } });
    igual([r.status, r.corpo.error, r.corpo.ok, r.corpo.nada_reservado], [esperado[0], esperado[1], undefined, undefined], "resposta");
    const fim = r.de(FINALIZA).map((s) => s.corpo as Record<string, unknown>);
    igual(fim.map((c) => [c.status, c.retry_seguro]), [["failed", esperado[2]]], "finalização");
    igual(erroGravado.test(String(fim[0].erro)), true, `erro gravado: ${fim[0].erro}`);
    igual([r.de(PROVEDOR).length, r.de("POST /rest/v1/whatsapp_messages").length], [1, 0], "um POST, nenhuma mensagem registrada");
  });
}

Deno.test("o POST ao provedor não segue redirect (307/308 repetiria o envio)", async () => {
  const r = await rodar();
  igual(r.redirects, ["error"], "redirect do POST");
});

Deno.test("enviado, mas a gravação falha ⇒ 200 com persisted:false", async () => {
  for (const rota of [FINALIZA, "POST /rest/v1/whatsapp_messages", "PATCH /rest/v1/whatsapp_conversations"]) {
    const r = await rodar({ rotas: { [rota]: () => FALHA } });
    igual([r.status, r.corpo.ok, r.corpo.persisted, r.de(PROVEDOR).length], [200, true, false, 1], rota);
  }
});

// LGPD: quem pediu PARAR nunca recebe, nem quando o PARAR ficou na conversa da outra variante do número.
Deno.test("opt_out na própria conversa ⇒ 409, sem reservar nem postar", async () => {
  const r = await rodar({ rotas: {
    // a 2ª leitura (variantes) vem vazia: a linha lida primeiro basta para barrar
    [CONVERSA_LE]: (n) => ({ corpo: n === 1 ? [{ ...linhaConversa, opt_in_status: "opt_out" }] : [] }) } });
  igual([r.status, r.corpo.error, r.de(RESERVA).length, r.de(PROVEDOR).length], [409, "opt_out", 0, 0], "resposta");
});

Deno.test("opt_out na variante sem o 9 ⇒ 409, sem reservar nem postar", async () => {
  const r = await rodar({ rotas: { [CONVERSA_LE]: (n) => ({ corpo: n === 1 ? [linhaConversa] : [{ id: OPERADOR }] }) } });
  igual([r.status, r.corpo.error, r.de(RESERVA).length, r.de(PROVEDOR).length], [409, "opt_out", 0, 0], "resposta");
  const busca = r.de(CONVERSA_LE)[1].busca;
  igual([busca.get("opt_in_status"), busca.get("phone_key")?.includes("37999990001"), busca.get("phone_key")?.includes("3799990001")],
    ["eq.opt_out", true, true], "confere as duas variantes do número");
});

// Só `reservado` com id e token autoriza o POST; toda outra resposta da reserva é recusa.
for (const [nome, corpo, esperado] of [
  ["teto_excedido", reserva("teto_excedido"), [429, "teto_diario", undefined]],
  ["cap_meta", reserva("cap_meta"), [429, "cap_meta", undefined]],
  ["conflito_payload", reserva("conflito_payload"), [409, "conflito_payload", undefined]],
  ["vaga_recusada:prazo_divergente", reserva("vaga_recusada:prazo_divergente"), [409, "vaga_recusada", "prazo_divergente"]],
  ["vaga_recusada:sem_entrega", reserva("vaga_recusada:sem_entrega"), [409, "vaga_recusada", "sem_entrega"]],
  ["duplicata", [{ resultado: "duplicata", send_id: SEND, status_existente: "sent", claim_token: null }], [409, "duplicate", undefined]],
  ["duas linhas", [...reserva("reservado"), ...reserva("reservado")], [500, "falha ao reservar envio", undefined]],
  ["reservado sem send_id", [{ ...reserva("reservado")[0], send_id: null }], [500, "falha ao reservar envio", undefined]],
  ["reservado sem token", [{ ...reserva("reservado")[0], claim_token: null }], [500, "falha ao reservar envio", undefined]],
] as Array<[string, unknown, [number, string, string | undefined]]>) {
  Deno.test(`reserva: ${nome} ⇒ ${esperado[0]} ${esperado[1]}, sem POST`, async () => {
    const r = await rodar({ rotas: { [RESERVA]: () => ({ corpo }) } });
    igual([r.status, r.corpo.error, r.corpo.motivo], esperado, "resposta");
    igual([r.de(PROVEDOR).length, r.de(FINALIZA).length], [0, 0], "nenhum POST, nada finalizado");
  });
}

Deno.test("provedor que não responde: o POST tem limite de 15 s ⇒ send_incerto, sem retry_seguro", async () => {
  const real = AbortSignal.timeout;
  const limites: number[] = [];
  // o sinal já nasce vencido (o teste não espera 15 s); o provedor falso o respeita, como o fetch de verdade
  AbortSignal.timeout = (ms: number) => { limites.push(ms); return ms !== 15_000 ? real.call(AbortSignal, ms) : AbortSignal.abort(new DOMException("Signal timed out.", "TimeoutError")); };
  try {
    const r = await rodar({ respeitaSinal: true });
    igual(limites, [3_000, 3_000, 15_000], "limite dos vetos e do POST ao provedor (somados, menos que os 30 s do motor)");
    igual([r.status, r.corpo.error, r.de(PROVEDOR).length], [502, "send_incerto", 1], "resposta");
    igual(r.de(FINALIZA).map((s) => [(s.corpo as Record<string, unknown>).status, (s.corpo as Record<string, unknown>).retry_seguro]),
      [["failed", false]], "pode ter saído: nunca reenvia sozinho");
  } finally {
    AbortSignal.timeout = real;
  }
});
