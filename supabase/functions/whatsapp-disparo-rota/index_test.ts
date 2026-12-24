// Teste do HANDLER (a FIAÇÃO do index.ts): plano.ts tem teste próprio, mas nada provava que o motor grava o que ela
// decide, nem que PARA o lote (revisão do Fable depois do #4788). A edge roda inteira, com `fetch` e relógio falsos: a
// send-template é simulada, e o ledger é um dublê COM ESTADO — a 2ª execução vê o que a 1ª gravou.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/whatsapp-disparo-rota/
import { ENV_TESTE, igual, instalarHarness, registrarCasosDeGate } from "../_shared/harness-handler_test.ts";
import { VERSAO } from "./versao.ts";

const h = instalarHarness({ ...ENV_TESTE, D360_BASE_URL: "https://d360-de-teste.invalid", D360_API_KEY: "chave-de-teste" });
// Import COMPUTADO de propósito (ver disparar-pedidos-aprovados/index_test.ts): o type-check é do edges:typecheck.
await import(new URL("./index.ts", import.meta.url).href);

registrarCasosDeGate("whatsapp-disparo-rota", h, VERSAO);

const AGORA = Date.parse("2026-12-21T12:00:00Z"); // segunda, 09:00 em SP; rota na terça 22/12
const A = "00000000-0000-0000-0000-00000000000a"; // visit_score maior ⇒ 1º do lote
const B = "00000000-0000-0000-0000-00000000000b";
const C = "00000000-0000-0000-0000-00000000000c";
const D = "00000000-0000-0000-0000-00000000000d";
const VENDEDORA = "00000000-0000-0000-0000-0000000000f0";
const CONVERSA = "00000000-0000-0000-0000-0000000000c0";
const FONE: Record<string, string> = { [A]: "37999990001", [B]: "37999990002", [C]: "37999990003", [D]: "37999990004" };
const chave = (cliente: string) => `proposta:${cliente}:2026-12-22`;

type Resposta = { status?: number; corpo: unknown };
type Linha = Record<string, unknown> & { id: string; customer_user_id: string; decisao: string; motivo: string | null };
type Envio = { phoneE164: string; dedupeKey: string; origem: string; templateNome: string; bodyParams: string[] };
/** O banco que sobrevive entre execuções: o ledger do motor e os orçamentos gravados. */
type Banco = { ledger: Linha[]; orcamentos: Array<Record<string, unknown>> };
const bancoNovo = (): Banco => ({ ledger: [], orcamentos: [] });

const eq = (b: URLSearchParams, coluna: string) => b.get(coluna)?.replace(/^eq\./, "");
const RECIBO: Resposta = { corpo: { ok: true, wa_message_id: "wamid.TESTE", conversationId: CONVERSA, persisted: true } };

type Opcoes = {
  clientes?: string[];
  /** Clientes cujo histórico de pedidos não lê / vem vazio. */
  leituraFalha?: string[]; semHistorico?: string[];
  /** Resposta do portão por cliente (undefined = reserva de verdade no ledger). */
  reserva?: (cliente: string, corpo: Record<string, unknown>) => Resposta | undefined;
  /** A reserva GRAVA a vaga, mas a resposta se perde. */
  reservaSemResposta?: string[];
  /** Vendedora de cada cliente (default: a mesma). */
  vendedoraDe?: Record<string, string>;
  /** Milissegundos que cada cotação consome do relógio. */
  msPorCotacao?: number;
  /** PATCH do ledger que não pega: 0 linhas para o corpo que casar. */
  patchNaoPega?: (corpo: Record<string, unknown>) => boolean;
  /** PATCH do ledger que dá ERRO para o corpo que casar. */
  patchErro?: (corpo: Record<string, unknown>) => boolean;
  /** Linhas de aceite por cliente (default: todos aceitaram). `revogado` não conta; `phone_key` pode ser a chave sem o 9. */
  aceites?: Array<{ customer_user_id: string; phone_key?: string; revogado?: boolean }>;
  aceiteNaoLe?: boolean;
  /** Milissegundos gastos antes do laço, na elegibilidade. */
  msAntesDoLaco?: number;
  inelegiveis?: string[];
  /** A chave geral do canal (`envio_ativo`): desligada, o cron só simula. */
  chaveDesligada?: boolean;
  /** O insert em LOTE no ledger dá erro. */
  loteNaoGrava?: boolean;
  /** `{ simular: true }` no comando. */
  simular?: boolean;
  /** O orçamento não grava. */
  orcamentoFalha?: boolean;
};
/** Uma execução do motor. `envio` é a send-template simulada (pode lançar: rede). `clientes` vem na ordem da fila. */
async function executar(
  banco: Banco, envio: (e: Envio) => Resposta,
  { clientes = [A, B], leituraFalha = [], semHistorico = [], reserva, reservaSemResposta = [], vendedoraDe = {}, msPorCotacao = 0, patchNaoPega, patchErro, orcamentoFalha, simular,
    aceites, aceiteNaoLe, msAntesDoLaco = 0, inelegiveis = [], chaveDesligada = false, loteNaoGrava = false }: Opcoes = {},
) {
  let agora = AGORA;
  const DateReal = globalThis.Date;
  const erroReal = console.error;
  const envios: Envio[] = [];
  const antes = banco.ledger.length;
  const chamadas = { cotacao: 0, reserva: 0, insertsNoLedger: 0 };
  const linhasDeAceite = (aceites ?? clientes.map((id) => ({ customer_user_id: id }))) as NonNullable<Opcoes["aceites"]>;

  const rotas: Record<string, (busca: URLSearchParams, corpo: Record<string, unknown>) => Resposta> = {
    "POST /rest/v1/acoes_execucoes": () => ({ status: 201, corpo: { id: "reg" } }),
    "PATCH /rest/v1/acoes_execucoes": () => ({ corpo: [] }),
    "GET /rest/v1/route_schedule": () => ({ corpo: [{ weekday: 2, city: "DIVINOPOLIS", uf: "MG", is_daily: false, ativo: true }] }),
    "GET /rest/v1/route_calendar_override": () => ({ corpo: [] }),
    // capacidade 0 ⇒ ninguém vai para a ligação: os dois clientes caem na fila do WhatsApp
    "GET /rest/v1/route_disparo_config": () => ({ corpo: [{ win_back_reserva_pct: 0, cold_start_piso_dia: 0, capacidade_ligacoes_dia: 0,
      cadencia_min_dias: 3, disparo_inicio: "08:00:00", disparo_corte: "18:00:00" }] }),
    "GET /rest/v1/whatsapp_disparo_rota_config": () => ({ corpo: [{ envio_ativo: !chaveDesligada, modo_geral: true, piloto_clientes: [],
      max_envios_dia: 10, supressao_compra_dias: 7, cadencia_proposta_dias: 14 }] }),
    "GET /rest/v1/whatsapp_templates": () => ({ corpo: [{ corpo_referencia: "Olá, {{1}}! Entrega de {{2}}: {{3}}.", ativo: true }] }),
    "GET /rest/v1/customer_visit_scores": () => ({ corpo: clientes.map((id, i) => ({ customer_user_id: id, farmer_id: vendedoraDe[id] ?? VENDEDORA,
      city: "DIVINOPOLIS (MG)", visit_score: 90 - 10 * i })) }),
    "GET /rest/v1/customer_metrics_mv": () => ({ corpo: clientes.map((id) => ({ customer_user_id: id, ticket_medio_90d: 1000,
      intervalo_medio_dias: 30, dias_desde_ultima_compra: 40, is_cold_start: false })) }),
    "GET /rest/v1/route_contact_log": () => ({ corpo: [] }),
    // A regra da cadência do SQL (whatsapp_disparo_rota_elegibilidade, CTE `tentativa`): só estas decisões do ledger
    // seguram o cliente pelos 14 dias. A função de verdade é provada no Postgres por db/test-whatsapp-disparo-rota.sh.
    "POST /rest/v1/rpc/whatsapp_disparo_rota_elegibilidade": (_b, c) => (agora += msAntesDoLaco, { corpo: (c.p_customer_ids as string[]).map((id) => ({
      cliente_id: id, comprou_recente: inelegiveis.includes(id), opt_out: false, janela_aberta: false,
      proposta_recente: banco.ledger.some((l) => l.customer_user_id === id && ["reservado", "enviado", "incerto"].includes(l.decisao)) })) }),
    "GET /rest/v1/sales_orders": (b) => leituraFalha.includes(eq(b, "customer_user_id")!) ? { status: 400, corpo: { code: "XX000", message: "falha simulada" } }
      : semHistorico.includes(eq(b, "customer_user_id")!) ? { corpo: [] } : ({ corpo: ["2026-10-20", "2026-11-19"].map((dia) => ({ id: `${eq(b, "customer_user_id")}-${dia}`,
      account: "oben", order_date_kpi: dia, created_at: `${dia}T12:00:00Z`, status: "faturado" })) }),
    "GET /rest/v1/order_items": (b) => ({ corpo: ["2026-10-20", "2026-11-19"].map((dia) => ({ omie_codigo_produto: 111, quantity: 2,
      unit_price: 10, sales_order_id: `${eq(b, "customer_user_id")}-${dia}` })) }),
    "GET /rest/v1/omie_products": () => ({ corpo: [{ omie_codigo_produto: 111, descricao: "Lixa 120", ativo: true }] }),
    "GET /rest/v1/farmer_recommendations": () => ({ corpo: [] }),
    "GET /rest/v1/profiles": (b) => ({ corpo: [{ name: "Ana", razao_social: null, phone: FONE[eq(b, "user_id")!], cnpj: null, document: "1" }] }),
    "POST /rest/v1/rpc/get_whatsapp_proposta_cotacao": () => {
      agora += msPorCotacao;
      chamadas.cotacao++;
      return { corpo: [{ omie_codigo_produto: 111, product_id: "p1", codigo: "LX",
        descricao: "Lixa 120", unidade: "UN", ativo: true, estoque: 100, preco: 10, fonte_preco: "praticado" }] };
    },
    "GET /rest/v1/whatsapp_conversations": () => ({ corpo: [] }),
    // aplica os filtros que VIEREM: filtrar por telefone, ou esquecer o revogado, muda o resultado
    // paginar sem ordem estável pula linha: sem `order=id` o dublê recusa
    "GET /rest/v1/whatsapp_consentimentos": (b) => aceiteNaoLe || b.get("order") !== "id.asc" ? { status: 400, corpo: { code: "XX000", message: "falha simulada" } }
      : { corpo: linhasDeAceite.filter((l) => b.get("finalidade") === "eq.ofertas" && b.get("customer_user_id")!.includes(l.customer_user_id)
          && !(b.get("revogado_em") === "is.null" && l.revogado) && (!b.get("phone_key") || b.get("phone_key")!.includes(l.phone_key ?? FONE[l.customer_user_id])))
          .slice(Number(b.get("offset") ?? 0), Number(b.get("offset") ?? 0) + 1000).map((l) => ({ customer_user_id: l.customer_user_id })) },
    "POST /rest/v1/rpc/whatsapp_disparo_rota_reservar": (_b, c) => {
      chamadas.reserva++;
      const recusa = reserva?.(String(c.p_customer_user_id), c);
      if (recusa) return recusa;
      const id = `vaga-${banco.ledger.length + 1}`;
      banco.ledger.push({ id, customer_user_id: String(c.p_customer_user_id), decisao: "reservado", motivo: null,
        data_rota: c.p_data_rota, dedupe_key: c.p_dedupe_key, execucao_id: c.p_execucao_id,
        send_id: null, criado_em: new DateReal(agora).toISOString() });
      if (reservaSemResposta.includes(String(c.p_customer_user_id))) return { status: 400, corpo: { code: "XX000", message: "resposta perdida" } };
      return { corpo: [{ resultado: "reservado", log_id: id }] };
    },
    "GET /rest/v1/whatsapp_disparo_rota_log": (b) => ({ corpo: banco.ledger.filter((l) => l.decisao === eq(b, "decisao")
      && l.data_rota === eq(b, "data_rota") && b.get("customer_user_id")!.includes(l.customer_user_id)) 
      // o select projeta `simulacao:detalhe->>simulacao`
      .map((l) => ({ ...l, simulacao: (l.detalhe as Record<string, unknown> | undefined)?.simulacao === true ? "true" : null })) }),
    "POST /rest/v1/whatsapp_disparo_rota_log": (_b, c) => {
      if (loteNaoGrava && Array.isArray(c)) return { status: 400, corpo: { code: "XX000", message: "falha simulada" } };
      chamadas.insertsNoLedger++;
      for (const l of Array.isArray(c) ? c : [c]) banco.ledger.push({ ...l, id: `log-${banco.ledger.length + 1}` } as Linha);
      return { status: 201, corpo: null };
    },
    "PATCH /rest/v1/whatsapp_disparo_rota_log": (b, c) => {
      if (patchErro?.(c)) return { status: 400, corpo: { code: "XX000", message: "falha simulada" } };
      if (patchNaoPega?.(c)) return { corpo: [] };
      const filtros = [...b.keys()].filter((k) => k !== "select");
      const alvo = banco.ledger.filter((l) => filtros.every((k) => {
        const f = b.get(k)!;
        if (f === "is.null") return l[k] === null;
        return f.startsWith("lt.") ? String(l[k]) < f.slice(3) : l[k] === f.replace(/^eq\./, "");
      }));
      alvo.forEach((l) => Object.assign(l, c));
      return { corpo: alvo.map((l) => ({ id: l.id })) };
    },
    "POST /rest/v1/sales_orders": (_b, c) => { if (orcamentoFalha) return { status: 400, corpo: { code: "XX000", message: "falha simulada" } }; banco.orcamentos.push(c); return { status: 201, corpo: { id: `orc-${banco.orcamentos.length}` } }; },
    "POST /functions/v1/whatsapp-send-template": (_b, c) => { envios.push(c as Envio); return envio(c as Envio); },
  };

  h.limpar();
  h.responderForaDoGate(async (r) => {
    const url = new URL(r.url);
    const rota = `${r.method} ${url.pathname}`;
    const texto = await r.text();
    if (!rotas[rota]) throw new Error(`rota inesperada: ${rota}`);
    // `fetchAll` lê até a página vazia: tudo cabe na 1ª
    const paginaSeguinte = r.method === "GET" && !url.pathname.endsWith("/whatsapp_consentimentos") && Number(url.searchParams.get("offset") ?? 0) > 0;
    const { status = 200, corpo } = paginaSeguinte ? { corpo: [] } : rotas[rota](url.searchParams, texto ? JSON.parse(texto) : {});
    return new Response(corpo === null ? null : JSON.stringify(corpo), { status, headers: { "content-type": "application/json" } });
  });
  globalThis.Date = class extends DateReal {
    constructor(...a: unknown[]) { super(...((a.length === 0 ? [agora] : a) as [number])); }
    static override now() { return agora; }
  } as DateConstructor;
  const logs: string[] = [];
  console.error = (...a: unknown[]) => { logs.push(a.map(String).join(" ")); };
  try {
    const resp = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/whatsapp-disparo-rota`, {
      method: "POST",
      headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
      body: JSON.stringify({ origem: "cron", ...(simular ? { simular } : {}) }),
    }));
    const corpo = await resp.json();
    igual([resp.status, corpo.ok, corpo.bloqueios, corpo.avaliados], [200, true, [...(simular ? ["simulacao_pedida"] : []), ...(chaveDesligada ? ["chave_desligada"] : [])], clientes.length], `a execução foi até o envio: ${logs.join(" | ")}`);
    return { corpo, envios, chamadas, decisoes: banco.ledger.slice(antes).map((l) => [l.customer_user_id, l.decisao, l.motivo]) };
  } finally {
    globalThis.Date = DateReal;
    console.error = erroReal;
  }
}

const ANTES_DA_RESERVA: Resposta = { status: 500, corpo: { error: "falha ao ler template", nada_reservado: true } };
const SEM_A_MARCA: Resposta = { status: 500, corpo: { error: "falha ao ler template" } };

Deno.test("CONTROLE: com recibo ⇒ os dois clientes ficam 'enviado', com o wa_message_id e o orçamento da conversa", async () => {
  const banco = bancoNovo();
  const r = await executar(banco, () => RECIBO);
  igual(r.decisoes, [[A, "enviado", "enviado"], [B, "enviado", "enviado"]], "ledger");
  igual(r.envios, [A, B].map((c) => ({ templateNome: "colacor_proposta_recompra", phoneE164: `+55${FONE[c]}`, dedupeKey: chave(c),
    bodyParams: ["Ana", "amanhã (22/12)", "2× Lixa 120"], origem: "proposta" })), "pedidos de envio");
  igual(banco.ledger.map((l) => [(l.detalhe as Record<string, unknown>).wa_message_id, l.orcamento_id]),
    [["wamid.TESTE", "orc-1"], ["wamid.TESTE", "orc-2"]], "recibo e orçamento na vaga");
  igual(banco.orcamentos.map((o) => [o.customer_user_id, o.total, o.whatsapp_conversation_id, o.whatsapp_proposta_dedupe]),
    [[A, 20, CONVERSA, chave(A)], [B, 20, CONVERSA, chave(B)]], "orçamentos");
  igual([r.corpo.por_decisao, r.corpo.parou_por], [{ enviado: 2 }, null], "resumo");
});

Deno.test("500 com nada_reservado ⇒ 'falhou' com o motivo, sem orçamento, e o lote SEGUE para o próximo cliente", async () => {
  const banco = bancoNovo();
  const r = await executar(banco, (e) => e.dedupeKey === chave(A) ? ANTES_DA_RESERVA : RECIBO);
  igual(r.decisoes, [[A, "falhou", "antes_da_reserva:falha ao ler template"], [B, "enviado", "enviado"]], "ledger");
  igual([banco.orcamentos.map((o) => o.customer_user_id), r.corpo.parou_por], [[B], null], "orçamento só de quem recebeu");
  igual((banco.ledger[0].detalhe as Record<string, unknown>).http, 500, "o status fica no detalhe da vaga");
});

// O cliente que SEMPRE falha não segura a fila: era o 1º em toda execução e adiava todos os outros.
const RECUSA: Resposta = { status: 502, corpo: { error: "send_failed", detail: { error: { code: 131009 } } } };
for (const [nome, resposta, leituraFalha] of [
  ["recusa do provedor", RECUSA, []],
  ["falha antes da reserva", ANTES_DA_RESERVA, []],
  ["leitura do histórico", RECIBO, [A]],
] as Array<[string, Resposta, string[]]>) {
  Deno.test(`cliente com falha permanente (${nome}): os outros recebem, e na execução seguinte ele vai para o fim`, async () => {
    const banco = bancoNovo();
    const envio = (e: Envio) => e.dedupeKey === chave(A) ? resposta : RECIBO;
    const r1 = await executar(banco, envio, { clientes: [A, B, C], leituraFalha });
    igual(r1.decisoes.map((d) => d.slice(0, 2)), [[A, "falhou"], [B, "enviado"], [C, "enviado"]], "1ª execução");
    const r2 = await executar(banco, envio, { clientes: [A, D], leituraFalha });
    igual(r2.decisoes.map((d) => d.slice(0, 2)), [[D, "enviado"], [A, "falhou"]], "2ª execução: quem falhou é o último");
  });

  Deno.test(`3 falhas seguidas (${nome}) ⇒ parece geral: o lote PARA; na execução seguinte quem não foi tentado vem antes`, async () => {
    const banco = bancoNovo();
    const clientes = [A, B, C, D];
    const todos = leituraFalha.length > 0 ? clientes : [];
    const r = await executar(banco, () => resposta, { clientes, leituraFalha: todos });
    const parou = todos.length > 0 ? "falha_de_leitura" : "envio_falhou";
    igual(r.decisoes.map((d) => d.slice(0, 2)), [[A, "falhou"], [B, "falhou"], [C, "falhou"], [D, "adiado"]], "ledger");
    igual([r.corpo.parou_por, r.envios.length, banco.orcamentos.length], [parou, todos.length > 0 ? 0 : 3, 0], "parou no 3º");
    const r2 = await executar(banco, () => RECIBO, { clientes });
    igual(r2.decisoes.map((d) => d[0]), [D, A, B, C], "ordem da execução seguinte");
  });
}

Deno.test("um envio no meio zera a conta: falhas espalhadas não param o lote", async () => {
  const banco = bancoNovo();
  const E = "00000000-0000-0000-0000-00000000000e";
  FONE[E] = "37999990005";
  const r = await executar(banco, (e) => e.dedupeKey === chave(C) ? RECIBO : RECUSA, { clientes: [A, B, C, D, E] });
  igual(r.decisoes.map((d) => d[1]), ["falhou", "falhou", "enviado", "falhou", "falhou"], "ledger");
  igual(r.corpo.parou_por, null, "não parou");
});

Deno.test("falha de OUTRA rota não muda a ordem de hoje", async () => {
  const banco = bancoNovo();
  banco.ledger.push({ id: "velha", customer_user_id: A, decisao: "falhou", motivo: "recusa_do_provedor", data_rota: "2026-12-15" });
  const r = await executar(banco, () => RECIBO);
  igual(r.decisoes.map((d) => d[0]), [A, B], "ordem da fila");
});

Deno.test("o MESMO 500 sem a marca ⇒ 'incerto' (pode ter saído), e o lote PARA", async () => {
  const banco = bancoNovo();
  const r = await executar(banco, () => SEM_A_MARCA);
  igual(r.decisoes, [[A, "incerto", "envio_incerto:500"], [B, "adiado", "envio_incerto"]], "ledger");
  igual([r.envios.length, banco.orcamentos.length, r.corpo.parou_por], [1, 0, "envio_incerto"], "um pedido só, nenhum orçamento");
});

Deno.test("send-template sem resposta (rede) ⇒ 'incerto', e o lote PARA", async () => {
  const banco = bancoNovo();
  const r = await executar(banco, () => { throw new Error("conexão caiu"); });
  igual(r.decisoes, [[A, "incerto", "chamada_edge_envio_falhou"], [B, "adiado", "envio_incerto"]], "ledger");
  igual([r.envios.length, banco.orcamentos.length], [1, 0], "um pedido só, nenhum orçamento");
});

Deno.test("falha antes da reserva não tira o cliente da fila: a próxima execução envia a ele", async () => {
  const banco = bancoNovo();
  await executar(banco, () => ANTES_DA_RESERVA);
  igual(banco.ledger.map((l) => l.decisao), ["falhou", "falhou"], "a 1ª execução falhou para os dois");
  const r = await executar(banco, () => RECIBO);
  igual(r.decisoes, [[A, "enviado", "enviado"], [B, "enviado", "enviado"]], "os dois voltam à fila e recebem");
  igual(r.envios.map((e) => e.dedupeKey), [chave(A), chave(B)], "com a MESMA chave de idempotência");
});

Deno.test("CONTROLE da cadência: depois de um 'incerto', a próxima execução pula o cliente e não reenvia", async () => {
  const banco = bancoNovo();
  await executar(banco, () => SEM_A_MARCA);
  const r = await executar(banco, () => RECIBO);
  igual(r.decisoes, [[A, "pulado", "cadencia_proposta"], [B, "enviado", "enviado"]], "só o cliente sem tentativa recebe");
  igual(r.envios.map((e) => e.dedupeKey), [chave(B)], "nenhum pedido novo ao cliente incerto");
});

// Sem recibo do provedor não existe "enviado" nem orçamento, venha a resposta como vier.
for (const [nome, resposta, decisao] of [
  ["200 ok sem wa_message_id", { corpo: { ok: true, conversationId: CONVERSA } }, "incerto"],
  ["200 ok com wa_message_id em branco", { corpo: { ok: true, wa_message_id: "  ", conversationId: CONVERSA } }, "incerto"],
  ["200 ok com wa_message_id que não é texto", { corpo: { ok: true, wa_message_id: 1, conversationId: CONVERSA } }, "incerto"],
  ["200 com id mas sem ok", { corpo: { wa_message_id: "wamid.X", conversationId: CONVERSA } }, "incerto"],
  ["200 sem corpo", { corpo: null }, "incerto"],
  ["500 que ainda traz um id", { status: 500, corpo: { ok: true, wa_message_id: "wamid.X", conversationId: CONVERSA } }, "incerto"],
  ["502 send_incerto", { status: 502, corpo: { error: "send_incerto", detail: { error: {} } } }, "incerto"],
  ["502 send_failed", { status: 502, corpo: { error: "send_failed", detail: { error: { code: 131008 } } } }, "falhou"],
  ["409 duplicate de um envio 'sent'", { status: 409, corpo: { error: "duplicate", existing: { status: "sent" } } }, "pulado"],
  ["409 duplicate de um envio 'failed'", { status: 409, corpo: { error: "duplicate", existing: { status: "failed" } } }, "incerto"],
] as Array<[string, Resposta, string]>) {
  Deno.test(`sem recibo não há 'enviado': ${nome} ⇒ ${decisao}`, async () => {
    const banco = bancoNovo();
    const r = await executar(banco, (e) => e.dedupeKey === chave(A) ? resposta : RECIBO);
    igual(r.decisoes[0].slice(0, 2), [A, decisao], "decisão gravada");
    igual(banco.orcamentos.filter((o) => o.customer_user_id === A).length, 0, "nenhum orçamento para quem não tem recibo");
  });
}

// ── achados da revisão do Fable sobre #4788/#4794/#4797 ──
const E1 = "00000000-0000-0000-0000-0000000000e1";
const E2 = "00000000-0000-0000-0000-0000000000e2";
FONE[E1] = "37999990011";
FONE[E2] = "37999990012";
const ERRO_SQL: Resposta = { status: 400, corpo: { code: "22023", message: "parâmetro inválido" } };
const recusada = (resultado: string): Resposta => ({ corpo: [{ resultado, log_id: null }] });

for (const [nome, resposta] of [["erro da RPC", ERRO_SQL], ["resposta ambígua", { corpo: [] }]] as Array<[string, Resposta]>) {
  Deno.test(`reserva de UM cliente falha (${nome}) ⇒ fica 'falhou' sem envio, e os outros recebem`, async () => {
    const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B], reserva: (c) => c === A ? resposta : undefined });
    igual(r.decisoes.map((d) => d.slice(0, 2)), [[A, "falhou"], [B, "enviado"]], "ledger");
    igual(String(r.decisoes[0][2]).startsWith("reserva: "), true, `motivo: ${r.decisoes[0][2]}`);
    igual(r.envios.map((e) => e.dedupeKey), [chave(B)], "nada sai para quem não reservou");
  });
}

Deno.test("reserva gravou e a resposta se perdeu ⇒ a vaga é fechada como 'falhou' (não segura o cliente nem o teto), e a próxima execução envia", async () => {
  const banco = bancoNovo();
  const r1 = await executar(banco, () => RECIBO, { reservaSemResposta: [A] });
  igual(r1.decisoes, [[A, "falhou", "reserva: erro XX000"], [B, "enviado", "enviado"]], "uma linha só por cliente, e nenhuma viva sem dono");
  igual(r1.envios.map((e) => e.dedupeKey), [chave(B)], "nada saiu para A");
  const r2 = await executar(banco, () => RECIBO);
  igual(r2.envios.map((e) => e.dedupeKey), [chave(A)], "2ª execução");
});

Deno.test("reserva sem resposta e nem deu para conferir a vaga ⇒ o ledger diz isso, e o lote segue", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { reserva: (c) => c === A ? ERRO_SQL : undefined, patchErro: (c) => c.decisao === "falhou" });
  igual(r.decisoes, [[A, "falhou", "reserva: erro 22023 (vaga não conferida)"], [B, "enviado", "enviado"]], "ledger");
});

const vagaDeA = (campos: Record<string, unknown>): Linha => ({ id: "vaga-solta", customer_user_id: A, decisao: "reservado", motivo: "vaga reservada",
  data_rota: "2026-12-22", dedupe_key: chave(A), execucao_id: "outra", send_id: null, criado_em: "2026-12-21T11:59:00.000Z", ...campos });

for (const [nome, daVaga] of [
  ["a vaga é de OUTRA execução, em pleno envio", () => ({})],
  ["a linha desta execução já é 'enviado'", (c: Record<string, unknown>) => ({ execucao_id: c.p_execucao_id, decisao: "enviado" })],
] as Array<[string, (c: Record<string, unknown>) => Record<string, unknown>]>) {
  Deno.test(`reserva sem resposta e ${nome} ⇒ não encosta nela`, async () => {
    const banco = bancoNovo();
    let antes = "";
    await executar(banco, () => RECIBO, { reserva: (c, corpo) => {
      if (c !== A) return undefined;
      const vaga = vagaDeA(daVaga(corpo));
      antes = JSON.stringify(vaga);
      banco.ledger.push(vaga);
      return ERRO_SQL;
    } });
    igual(JSON.stringify(banco.ledger.find((l) => l.id === "vaga-solta")), antes, "vaga intacta");
    igual(banco.ledger.filter((l) => l.customer_user_id === A).map((l) => l.decisao).includes("falhou"), true, "a falha fica registrada à parte");
  });
}

Deno.test("vaga velha sem envio (a reserva gravou depois da conferência) ⇒ a execução seguinte a fecha, e o cliente recebe", async () => {
  const banco = bancoNovo();
  banco.ledger.push(vagaDeA({ criado_em: "2026-12-21T09:00:00.000Z" }));
  const r = await executar(banco, () => RECIBO);
  igual([banco.ledger[0].decisao, banco.ledger[0].motivo], ["falhou", "vaga sem envio liberada"], "vaga velha");
  igual(r.envios.map((e) => e.dedupeKey).sort(), [chave(A), chave(B)], "envios");
});

for (const [nome, campos] of [
  ["já consumida por um envio", { criado_em: "2026-12-21T09:00:00.000Z", send_id: "envio-1" }],
  ["recente (outra execução pode estar enviando)", {}],
  ["antiga com resultado INCERTO", { criado_em: "2026-12-21T09:00:00.000Z", decisao: "incerto" }],
] as Array<[string, Record<string, unknown>]>) {
  Deno.test(`vaga viva ${nome} ⇒ não é liberada, e o cliente não recebe de novo`, async () => {
    const banco = bancoNovo();
    banco.ledger.push(vagaDeA(campos));
    const r = await executar(banco, () => RECIBO);
    igual(banco.ledger[0].decisao, campos.decisao ?? "reservado", "vaga intacta");
    igual(r.envios.map((e) => e.dedupeKey), [chave(B)], "envios");
  });
}

Deno.test("reservas que falham com uma que funciona no meio não são seguidas: o lote não para", async () => {
  const falha = [A, C, E1];
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B, C, D, E1, E2], reserva: (c) => falha.includes(c) ? ERRO_SQL : undefined });
  igual(r.decisoes.map((d) => d[1]), ["falhou", "enviado", "falhou", "enviado", "falhou", "enviado"], "ledger");
  igual(r.corpo.parou_por, null, "não parou");
});

Deno.test("reserva falha para 3 seguidos ⇒ parece geral: o lote PARA", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B, C, D], reserva: () => ERRO_SQL });
  igual(r.decisoes.map((d) => d[1]), ["falhou", "falhou", "falhou", "adiado"], "ledger");
  igual([r.corpo.parou_por, r.envios.length], ["falha_na_reserva", 0], "parou no 3º");
});

Deno.test("leituras falhas com um cliente LIDO no meio (sem histórico) não são seguidas: o lote não para", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B, C, D, E1], leituraFalha: [A, B, D], semHistorico: [C] });
  igual(r.decisoes.map((d) => d[1]), ["falhou", "falhou", "pulado", "falhou", "enviado"], "ledger");
  igual(r.corpo.parou_por, null, "não parou");
});

Deno.test("falhas de etapas DIFERENTES não se somam: 2 leituras e 1 recusa do provedor não param o lote", async () => {
  const r = await executar(bancoNovo(), (e) => e.dedupeKey === chave(C) ? RECUSA : RECIBO, { clientes: [A, B, C, D], leituraFalha: [A, B] });
  igual(r.decisoes.map((d) => d[1]), ["falhou", "falhou", "falhou", "enviado"], "ledger");
  igual(r.corpo.parou_por, null, "não parou");
});

Deno.test("cliente pulado no meio não apaga as recusas do provedor: 3 envios recusados seguidos param o lote", async () => {
  const r = await executar(bancoNovo(), () => RECUSA, { clientes: [A, B, C, D, E1], reserva: (c) => c === B ? recusada("opt_out") : undefined });
  igual(r.decisoes.map((d) => d[1]), ["falhou", "pulado", "falhou", "falhou", "adiado"], "ledger");
  igual(r.corpo.parou_por, "envio_falhou", "parou na 3ª recusa");
});

for (const motivo of ["inbound_nao_reconciliado", "parada_sem_telefone", "cap_dia", "chave_desligada"]) {
  Deno.test(`reserva recusa por motivo GERAL (${motivo}) ⇒ o lote para no 1º, sem cotar os outros`, async () => {
    const r = await executar(bancoNovo(), () => RECIBO, { reserva: () => recusada(motivo) });
    igual(r.decisoes, [[A, "pulado", motivo], [B, "adiado", motivo]], "ledger");
    igual([r.corpo.parou_por, r.envios.length], [motivo, 0], "parou");
  });
}

Deno.test("3 parâmetros recusados (400) seguidos ⇒ parece o modelo da mensagem, não o cliente: o lote PARA", async () => {
  const r = await executar(bancoNovo(), () => ({ status: 400, corpo: { error: "template exige 3 parâmetros" } }), { clientes: [A, B, C, D] });
  igual(r.decisoes.map((d) => d[1]), ["falhou", "falhou", "falhou", "adiado"], "ledger");
});

Deno.test("carteiras em rodízio: a 1ª vendedora não consome o teto do dia sozinha", async () => {
  const V1 = "00000000-0000-0000-0000-0000000000f1";
  const V2 = "00000000-0000-0000-0000-0000000000f2";
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B, C, D, E1],
    vendedoraDe: { [A]: V1, [B]: V1, [C]: V1, [D]: V2, [E1]: V2 } });
  igual(r.envios.map((e) => e.dedupeKey), [D, A, E1, B, C].map(chave), "ordem dos envios (em 22/12 a 2ª carteira abre)");
});

// Proteções que nenhum teste prendia (mutações que sobreviviam).
Deno.test("orçamento de tempo: passados 110 s, o resto do lote é adiado", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B, C], msPorCotacao: 60_000 });
  igual(r.decisoes, [[A, "enviado", "enviado"], [B, "enviado", "enviado"], [C, "adiado", "orcamento_de_tempo"]], "ledger");
});

Deno.test("cotação que não grava na vaga ⇒ nenhum envio, e o lote PARA", async () => {
  const banco = bancoNovo();
  const r = await executar(banco, () => RECIBO, { patchNaoPega: (c) => "detalhe" in c && !("decisao" in c) });
  igual(r.decisoes, [[A, "falhou", "cotacao_nao_gravada_antes_do_envio"], [B, "adiado", "envio_falhou"]], "ledger");
  igual(r.envios.length, 0, "nada sai sem a cotação gravada");
});

Deno.test("vaga que não fecha depois do envio ⇒ o lote PARA", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { patchNaoPega: (c) => c.decisao === "enviado" });
  igual([r.envios.length, r.decisoes.map((d) => d[1]), r.corpo.parou_por], [1, ["reservado", "adiado"], "envio_enviado"], "um envio só");
});

Deno.test("vaga que não fecha depois de uma recusa do cliente ⇒ o lote PARA", async () => {
  const r = await executar(bancoNovo(), () => RECUSA, { patchNaoPega: (c) => c.decisao === "falhou" });
  igual([r.envios.length, r.decisoes.map((d) => d[1]), r.corpo.parou_por], [1, ["reservado", "adiado"], "envio_falhou"], "um pedido só");
});

Deno.test("enviado sem orçamento ⇒ pendência visível, e o lote PARA", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { orcamentoFalha: true });
  igual(r.decisoes, [[A, "enviado", "enviado_sem_orcamento"], [B, "adiado", "envio_enviado_sem_orcamento"]], "ledger");
  igual(r.envios.length, 1, "um envio só");
});

// Falha que não é do cliente não tira a vez dele (revisão do Fable sobre o #4797).
for (const [nome, resposta] of [
  ["a edge de envio recusou na porta (401)", { status: 401, corpo: { error: "Unauthorized" } }],
  ["teto diário de templates", { status: 429, corpo: { error: "teto_diario" } }],
  ["template inativo", { status: 409, corpo: { error: "template inativo (aguardando aprovação Meta?)" } }],
] as Array<[string, Resposta]>) {
  Deno.test(`falha geral (${nome}) ⇒ o lote PARA, e o 1º da fila continua o 1º na execução seguinte`, async () => {
    const banco = bancoNovo();
    const r = await executar(banco, () => resposta);
    igual(r.decisoes.map((d) => d.slice(0, 2)), [[A, "falhou"], [B, "adiado"]], "1ª execução");
    const r2 = await executar(banco, () => RECIBO);
    igual(r2.decisoes.map((d) => d[0]), [A, B], "ordem da execução seguinte");
  });
}

Deno.test("falha de leitura numa SIMULAÇÃO não tira a vez no envio real, mas conta entre simulações", async () => {
  const banco = bancoNovo();
  const r = await executar(banco, () => RECIBO, { simular: true, leituraFalha: [A] });
  igual([r.decisoes.map((d) => d.slice(0, 2)), r.envios.length], [[[A, "falhou"], [B, "simulado"]], 0], "simulação");
  const s = await executar(banco, () => RECIBO, { simular: true });
  igual(s.decisoes.map((d) => d[0]), [B, A], "simulação seguinte: quem falhou é o último");
  const real = await executar(banco, () => RECIBO);
  igual(real.decisoes.map((d) => d[0]), [A, B], "envio real: ordem da fila");
});

Deno.test("cidade que não grava na vaga ⇒ nenhum envio, o lote PARA, e o cliente não perde a vez", async () => {
  const banco = bancoNovo();
  const r = await executar(banco, () => RECIBO, { patchNaoPega: (c) => "rota_cidade" in c });
  igual(r.decisoes, [[A, "falhou", "cidade_nao_gravada"], [B, "adiado", "cidade_nao_gravada"]], "ledger");
  igual([r.envios.length, r.corpo.parou_por], [0, "cidade_nao_gravada"], "nada enviado");
  const r2 = await executar(banco, () => RECIBO);
  igual(r2.decisoes.map((d) => d[0]), [A, B], "ordem da execução seguinte");
});

for (const [codigo, ordem] of [["40001", [A, B]], ["22023", [B, A]]] as Array<[string, string[]]>) {
  Deno.test(`reserva com erro ${codigo} ⇒ ordem da execução seguinte: ${ordem[0] === A ? "a vez fica" : "vai para o fim"}`, async () => {
    const banco = bancoNovo();
    const erro: Resposta = { status: 400, corpo: { code: codigo, message: "falha simulada" } };
    const r = await executar(banco, () => { throw new Error("rede"); }, { reserva: (c) => c === A ? erro : { corpo: [{ resultado: "cap_dia", log_id: null }] } });
    igual(r.decisoes[0], [A, "falhou", `reserva: erro ${codigo}`], "1ª execução");
    const r2 = await executar(banco, () => RECIBO);
    igual(r2.decisoes.map((d) => d[0]), ordem, "ordem da execução seguinte");
  });
}

// ── aceite antes de cotar (revisão do Fable sobre a fila, 2026-12-24) ──
Deno.test("envio real: quem não tem aceite é pulado sem cotar nem reservar, e o tempo fica para quem tem", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B, C], aceites: [{ customer_user_id: C }], msPorCotacao: 60_000 });
  igual(r.decisoes, [[A, "pulado", "pre_sem_aceite_ofertas"], [B, "pulado", "pre_sem_aceite_ofertas"], [C, "enviado", "enviado"]], "ledger");
  igual([r.chamadas.cotacao, r.chamadas.reserva, r.corpo.por_decisao], [1, 1, { pulado: 2, enviado: 1 }], "só C foi cotado");
});

Deno.test("simulação: todos seguem cotados, quem tem aceite vem antes, e o detalhe diz quem tem", async () => {
  const banco = bancoNovo();
  const r = await executar(banco, () => RECIBO, { clientes: [A, B], aceites: [{ customer_user_id: B }], simular: true });
  igual(r.decisoes.map((d) => d.slice(0, 2)), [[B, "simulado"], [A, "simulado"]], "ledger");
  igual(banco.ledger.map((l) => (l.detalhe as Record<string, unknown>).tem_aceite_ofertas), [true, false], "detalhe");
  igual([r.chamadas.cotacao, r.chamadas.reserva], [2, 0], "cotados, sem reserva");
});

Deno.test("chave desligada (o estado de hoje): o cron cota e simula todos, mesmo sem nenhum aceite", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B], aceites: [], chaveDesligada: true });
  igual(r.decisoes.map((d) => d.slice(0, 2)), [[A, "simulado"], [B, "simulado"]], "ledger");
  igual([r.chamadas.cotacao, r.envios.length], [2, 0], "cotados, sem envio");
});

Deno.test("lote do ledger que não grava derruba a execução: decisão não some em silêncio", async () => {
  let erro = "";
  try { await executar(bancoNovo(), () => RECIBO, { aceites: [], loteNaoGrava: true }); } catch (e) { erro = String(e); }
  igual([erro.includes("500"), erro.includes("ledger: falha ao gravar decisões em lote")], [true, true], erro.slice(0, 300));
});

Deno.test("aceite revogado não conta; aceite guardado sem o 9 conta", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B],
    aceites: [{ customer_user_id: A, revogado: true }, { customer_user_id: B, phone_key: "3799990002" }] });
  igual(r.decisoes, [[A, "pulado", "pre_sem_aceite_ofertas"], [B, "enviado", "enviado"]], "ledger");
});

Deno.test("aceite na 2ª página da leitura não some", async () => {
  const aceites = [...Array.from({ length: 1000 }, () => ({ customer_user_id: A })), { customer_user_id: B }];
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B], aceites });
  igual(r.decisoes, [[A, "enviado", "enviado"], [B, "enviado", "enviado"]], "ledger");
});

Deno.test("a pré-checagem nunca autoriza: com aceite gravado, a recusa da reserva vale", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A],
    reserva: () => ({ corpo: [{ resultado: "sem_consentimento_ofertas", log_id: null }] }) });
  igual([r.decisoes, r.envios.length], [[[A, "pulado", "sem_consentimento_ofertas"]], 0], "nada saiu");
});

Deno.test("aceite que não lê derruba a execução: ninguém vira 'pulado' por erro de leitura", async () => {
  const banco = bancoNovo();
  let erro = "";
  try { await executar(banco, () => RECIBO, { aceiteNaoLe: true }); } catch (e) { erro = String(e); }
  igual([erro.includes("whatsapp_consentimentos/disparo-rota"), erro.includes("500"), banco.ledger.length], [true, true, 0], erro.slice(0, 300));
});

Deno.test("o orçamento de tempo conta desde o início, e pulados e adiados são gravados em lote", async () => {
  const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B, C, D], inelegiveis: [A, B], msAntesDoLaco: 111_000 });
  igual(r.decisoes, [[A, "pulado", "comprou_recente"], [B, "pulado", "comprou_recente"],
    [C, "adiado", "orcamento_de_tempo"], [D, "adiado", "orcamento_de_tempo"]], "ledger");
  igual([r.chamadas.insertsNoLedger, r.chamadas.cotacao, r.corpo.parou_por, r.corpo.por_decisao], [2, 0, "orcamento_de_tempo", { pulado: 2, adiado: 2 }],
    "2 gravações para 4 clientes, e o resumo conta todos");
});

for (const [nome, dona] of [["a 1ª", [A, B]], ["a 2ª", [C, D]]] as const) {
  // a carteira `dona` tem 2 aceites; a outra tem 1, no 2º lugar dela. Intercalar ANTES de separar poria os 2 na frente
  Deno.test(`o rodízio de carteiras vale dentro de quem tem aceite (${nome} carteira com mais aceites)`, async () => {
    const OUTRA = "00000000-0000-0000-0000-0000000000f1";
    const unico = dona[0] === A ? D : B;
    const r = await executar(bancoNovo(), () => RECIBO, { clientes: [A, B, C, D], vendedoraDe: { [C]: OUTRA, [D]: OUTRA },
      aceites: [...dona, unico].map((customer_user_id) => ({ customer_user_id })) });
    const ordem = r.envios.map((e) => e.dedupeKey);
    igual([ordem.length, ordem.indexOf(chave(unico)) < 2], [3, true], ordem.join());
  });
}
