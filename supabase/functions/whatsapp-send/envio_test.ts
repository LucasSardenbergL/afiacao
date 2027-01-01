// Uma intenção (chave), no máximo um POST; dúvida nunca reenvia; o POST vai ao telefone que o veto conferiu.
// O banco aqui é um dublê com o contrato das RPCs whatsapp_texto_*; o SQL de verdade é db/test-whatsapp-texto-reserva.sh.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness({ ...ENV_TESTE, D360_API_KEY: "d360-de-teste", D360_BASE_URL: "https://waba.exemplo.test" });
await import(new URL("./index.ts", import.meta.url).href);
const handler = h.handler();
const json = (v: unknown, status = 200) =>
  new Response(JSON.stringify(v), { status, headers: { "content-type": "application/json" } });

const K1 = "11111111-1111-4111-8111-111111111111";
const K2 = "22222222-2222-4222-8222-222222222222";
type Linha = { chave: string; texto: string; conversa: string; status: string; wa: string | null; id: string; de?: Linha };
type Conversa = { phone_e164: string | null; phone_key: string; opt_in_status?: string; last_inbound_at?: string | null };
const aceite = () => json({ messages: [{ id: "wamid.1" }] });
const DUVIDA = ["em_voo", "incerto", "enviado_sem_historico"];

function cenario(o: {
  conversa?: Conversa; provedor?: (r: Request) => Response | Promise<Response>; historico?: () => Response; atualizar?: () => Response;
  reserva?: () => Response; veto?: () => Response; finalizar?: () => Response | null;
} = {}) {
  h.limpar();
  const linhas: Linha[] = [];
  const posts: Array<{ to: string; redirect: string; texto: string }> = [];
  const lidas: string[] = [];
  h.responderForaDoGate(async (r) => {
    const { pathname, host } = new URL(r.url);
    if (!host.includes("supabase")) {
      const b = await r.clone().json();
      posts.push({ to: b.to, redirect: r.redirect, texto: b.text.body });
      return await (o.provedor ?? aceite)(r);
    }
    if (pathname.endsWith("/rpc/whatsapp_texto_reservar")) {
      if (o.reserva) return o.reserva();
      const b = await r.json();
      const ja = linhas.find((l) => l.chave === b.p_chave);
      const linha = (resultado: string, l?: Linha) =>
        json([{ resultado, envio_id: l?.id ?? null, status_existente: resultado === "reservado" ? null : l?.status ?? null, wa_message_id: l?.wa ?? null }]);
      const fim = (l: Linha) => linha("duplicado", l.de ?? l);
      if (ja) return ja.texto === b.p_texto && ja.conversa === b.p_conversa ? fim(ja) : linha("conflito_payload");
      const de = linhas.find((l) => l.conversa === b.p_conversa && l.texto === b.p_texto && DUVIDA.includes(l.status));
      if (de) {
        linhas.push({ chave: b.p_chave, texto: b.p_texto, conversa: b.p_conversa, status: "vinculado", wa: null, id: `e${linhas.length + 1}`, de });
        return fim(linhas[linhas.length - 1]);
      }
      const nova = { chave: b.p_chave, texto: b.p_texto, conversa: b.p_conversa, status: "em_voo", wa: null, id: `e${linhas.length + 1}` };
      linhas.push(nova);
      return linha("reservado", nova);
    }
    if (pathname.endsWith("/rpc/whatsapp_texto_finalizar")) {
      const falha = o.finalizar?.();
      if (falha) return falha;
      const b = await r.json();
      const l = linhas.find((x) => x.id === b.p_envio && x.status === "em_voo");
      if (l) { l.status = b.p_status; l.wa = b.p_wa_id; }
      return json(!!l);
    }
    if (pathname.endsWith("/rpc/whatsapp_texto_veto")) return o.veto?.() ?? json("livre");
    if (pathname === "/rest/v1/whatsapp_messages") return o.historico?.() ?? json([], 201);
    if (pathname === "/rest/v1/whatsapp_conversations" && r.method === "PATCH" && o.atualizar) return o.atualizar();
    if (pathname === "/rest/v1/whatsapp_conversations" && r.method === "GET") {
      lidas.push(new URL(r.url).searchParams.get("id") ?? "");
      return json({ opt_in_status: "opt_in", last_inbound_at: new Date().toISOString(), ...(o.conversa ?? { phone_e164: "+5537999990000", phone_key: "37999990000" }) });
    }
    return json([]);
  });
  const enviar = async (chave: unknown = K1, text = "oi", conversationId = "c1") => {
    const r = await handler(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/whatsapp-send`, {
      method: "POST",
      headers: { "content-type": "application/json", Authorization: "Bearer jwt-employee" },
      body: JSON.stringify({ conversationId, text, chave }),
    }));
    return { status: r.status, corpo: await r.json() };
  };
  return { enviar, posts, linhas, lidas };
}
const t = (name: string, fn: () => Promise<void>) => Deno.test({ name, fn, sanitizeOps: false, sanitizeResources: false });
const cair = () => { throw new TypeError("connection reset"); };

t("controle: envia uma vez, grava o desfecho e o POST tem redirect error", async () => {
  const c = cenario();
  const r = await c.enviar();
  igual([r.status, r.corpo.ok, r.corpo.persisted, c.posts.length, c.posts[0].redirect, c.linhas[0].status, c.linhas[0].wa],
    [200, true, true, 1, "error", "enviado", "wamid.1"], "envio");
});
t("aceite + queda de conexão + reenvio da mesma chave ⇒ 1 POST", async () => {
  const c = cenario({ provedor: cair });
  const a = await c.enviar();
  const b = await c.enviar();
  igual([a.status, a.corpo, b.status, b.corpo, c.posts.length, c.linhas[0].status],
    [502, { error: "send_incerto" }, 409, { error: "send_incerto" }, 1, "incerto"], "incerto não reenvia");
});
t("incerto: o mesmo texto com OUTRA chave também não sai", async () => {
  const c = cenario({ provedor: cair });
  await c.enviar(K1);
  const b = await c.enviar(K2);
  igual([b.status, b.corpo, c.posts.length], [409, { error: "send_incerto" }, 1], "dúvida");
});
t("duas chamadas concorrentes da mesma chave ⇒ 1 POST", async () => {
  const c = cenario();
  const rs = await Promise.all([c.enviar(), c.enviar()]);
  igual([c.posts.length, rs.filter((r) => r.status === 200).length >= 1], [1, true], "concorrência");
});
t("resposta perdida na tela: reenvio devolve o mesmo envio, sem POST", async () => {
  const c = cenario();
  await c.enviar();
  const b = await c.enviar();
  igual([b.status, b.corpo, c.posts.length], [200, { ok: true, duplicado: true, wa_message_id: "wamid.1", persisted: true }, 1], "duplicado");
});
t("enviado sem histórico: o reenvio continua avisando que não ficou registrado", async () => {
  const c = cenario({ historico: () => json({ message: "x", code: "57014" }, 500) });
  const a = await c.enviar();
  const b = await c.enviar();
  igual([a.corpo.persisted, b.corpo.persisted, b.corpo.duplicado, c.posts.length, c.linhas[0].status],
    [false, false, true, 1, "enviado_sem_historico"], "sem histórico");
});
t("mensagem gravada e só a conversa não atualizada: conta como registrada, e o reenvio diz o mesmo", async () => {
  const c = cenario({ atualizar: () => json({ message: "x", code: "57014" }, 500) });
  const a = await c.enviar();
  const b = await c.enviar();
  igual([a.corpo.persisted, b.corpo.persisted, c.posts.length, c.linhas[0].status], [true, true, 1, "enviado"], "conversa");
});
t("recusa provada é final para a chave; nova chave pode sair", async () => {
  let n = 0;
  const c = cenario({ provedor: () => n++ === 0 ? json({ error: { code: 131047 } }, 400) : aceite() });
  const a = await c.enviar(K1);
  const b = await c.enviar(K1);
  igual([a.status, a.corpo.error, a.corpo.nada_enviado, b.status, b.corpo, c.posts.length],
    [502, "send_failed", true, 409, { error: "recusado", nada_enviado: true }, 1], "final");
  igual([(await c.enviar(K2)).status, c.posts.length], [200, 2], "nova intenção");
});
for (const [nome, provedor] of [
  ["5xx", () => json({ error: { code: 131047 } }, 500)],
  ["4xx de código desconhecido", () => json({ error: { code: 999 } }, 400)],
  ["4xx ilegível", () => new Response("<html>", { status: 400 })],
  ["2xx sem id", () => json({ messages: [] })],
  ["2xx com id em branco", () => json({ messages: [{ id: "  " }] })],
  ["2xx com corpo interrompido", () => new Response('{"messages":[{"id":"wam', { status: 200 })],
] as Array<[string, () => Response]>) {
  t(`${nome} ⇒ incerto, e nada diz que não saiu`, async () => {
    const c = cenario({ provedor });
    const a = await c.enviar();
    await c.enviar(K2);
    igual([a.status, a.corpo, c.posts.length, c.linhas.map((l) => l.status)], [502, { error: "send_incerto" }, 1, ["incerto", "vinculado"]], nome);
  });
}
t("provedor mudo: o POST tem prazo de 15 s ⇒ incerto", async () => {
  const real = AbortSignal.timeout;
  const prazos: number[] = [];
  AbortSignal.timeout = (ms: number) => {
    prazos.push(ms);
    return ms === 15_000 ? AbortSignal.abort(new DOMException("Signal timed out.", "TimeoutError")) : real.call(AbortSignal, ms);
  };
  try {
    const c = cenario({ provedor: (r) => { r.signal.throwIfAborted(); return aceite(); } });
    const r = await c.enviar();
    igual([r.status, r.corpo.error, prazos.includes(15_000), c.linhas[0].status], [502, "send_incerto", true, "incerto"], "prazo");
  } finally {
    AbortSignal.timeout = real;
  }
});
for (const [nome, reserva] of [
  ["erro", () => json({ message: "x", code: "57014" }, 500)],
  ["migration ausente", () => json({ message: "x", code: "PGRST202" }, 404)],
  ["zero linhas", () => json([])],
  ["duas linhas", () => json([{ resultado: "reservado", envio_id: "e1" }, { resultado: "reservado", envio_id: "e2" }])],
  ["sem id", () => json([{ resultado: "reservado", envio_id: null }])],
  ["resultado desconhecido", () => json([{ resultado: "ok", envio_id: "e1" }])],
] as Array<[string, () => Response]>) {
  t(`reserva não conferida (${nome}) ⇒ 500, nada enviado e sem afirmar nada`, async () => {
    const c = cenario({ reserva });
    const r = await c.enviar();
    igual([r.status, r.corpo, c.posts.length], [500, { error: "reserva_nao_conferida" }, 0], nome);
  });
}
for (const chave of [null, "", "abc", 7]) {
  t(`sem chave válida (${JSON.stringify(chave)}) ⇒ 400 e nada enviado`, async () => {
    const c = cenario();
    const r = await c.enviar(chave);
    igual([r.status, r.corpo.error, c.posts.length, c.linhas.length], [400, "chave_obrigatoria", 0, 0], "chave");
  });
}
t("a mesma chave com outro texto ⇒ conflito, nada enviado", async () => {
  const c = cenario();
  await c.enviar(K1, "oi");
  const r = await c.enviar(K1, "tchau");
  igual([r.status, r.corpo.error, c.posts.length], [409, "conflito_payload", 1], "conflito");
});
t("veto recusou ⇒ a intenção é encerrada sem POST", async () => {
  const c = cenario({ veto: () => json("parada_sem_fato") });
  const r = await c.enviar();
  igual([r.status, r.corpo.nada_enviado, c.posts.length, c.linhas[0].status], [409, true, 0, "recusado"], "veto");
});
t("desfecho não gravado ⇒ segue em voo e bloqueado", async () => {
  const c = cenario({ finalizar: () => json({ message: "x", code: "57014" }, 500) });
  const a = await c.enviar(K1);
  const b = await c.enviar(K2);
  igual([a.status, b.corpo.error, c.posts.length, c.linhas[0].status], [200, "em_andamento", 1, "em_voo"], "fail-closed");
});

t("o que se reserva é o que se posta: texto exato e a conversa do pedido", async () => {
  const c = cenario();
  await c.enviar(K1, "  dois  espaços ", "c1");
  await c.enviar(K2, "outro", "c2");
  igual(c.linhas.map((l) => [l.conversa, l.texto]), [["c1", "  dois  espaços "], ["c2", "outro"]], "reserva");
  igual([c.posts.map((p) => p.texto), c.lidas], [["  dois  espaços ", "outro"], ["eq.c1", "eq.c2"]], "post");
});
t("duas abas, 409 perdido: a chave barrada não posta depois que o 1º envio termina", async () => {
  let soltar = () => {};
  const espera = new Promise<void>((r) => { soltar = r; });
  const c = cenario({ provedor: async () => { await espera; return aceite(); } });
  const a = c.enviar(K1);
  while (c.posts.length === 0) await new Promise((r) => setTimeout(r, 1));
  const b = await c.enviar(K2);
  soltar();
  const depois = [(await a).status, await c.enviar(K2)];
  igual([b.corpo, c.posts.length], [{ error: "em_andamento" }, 1], "em voo não é incerto");
  igual(depois, [200, { status: 200, corpo: { ok: true, duplicado: true, wa_message_id: "wamid.1", persisted: true } }], "vinculada");
});

// destino
for (const [phone_key, phone_e164, to] of [
  ["37999990000", "+5537999990000", "5537999990000"],
  ["3799990000", "+553799990000", "553799990000"],
  ["33987654321", "+5533987654321", "5533987654321"],
  ["+33987654321", "+33987654321", "33987654321"],
] as Array<[string, string, string]>) {
  t(`destino: chave ${phone_key} ⇒ ${to}`, async () => {
    const c = cenario({ conversa: { phone_key, phone_e164 } });
    igual([(await c.enviar()).status, c.posts.map((p) => p.to)], [200, [to]], "destino");
  });
}
for (const [phone_key, phone_e164] of [
  ["33987654321", "33987654321"], ["33987654321", "+33987654321"], ["+33987654321", "+5533987654321"],
  ["+33987654321", "+3398765432 ramal 1"], ["37999990000", null],
] as Array<[string, string | null]>) {
  t(`telefone incoerente: chave ${phone_key}, telefone ${phone_e164} ⇒ 409`, async () => {
    const c = cenario({ conversa: { phone_key, phone_e164 } });
    const r = await c.enviar();
    igual([r.status, r.corpo.error, c.posts.length], [409, "telefone_incoerente", 0], "incoerente");
  });
}
t("telefone trocado entre a leitura e o veto ⇒ 409, nada enviado", async () => {
  const c = cenario({ veto: () => json("telefone_mudou") });
  const r = await c.enviar();
  igual([r.status, r.corpo.error, c.posts.length], [409, "telefone_incoerente", 0], "troca");
});
t("opt-out de outro telefone não barra: a edge não procura variantes por conta própria", async () => {
  const c = cenario({ conversa: { phone_key: "+33987654321", phone_e164: "+33987654321" } });
  await c.enviar();
  const buscas = h.chamadasForaDoGate().filter((r) => new URL(r.url).searchParams.has("phone_key")).length;
  igual([buscas, c.posts.length], [0, 1], "busca");
});

// janela
const ha = (ms: number) => new Date(Date.now() - ms).toISOString();
const H = 3_600_000;
for (const [nome, last_inbound_at, esperado] of [
  ["23h59", ha(24 * H - 60_000), 200], ["24h01", ha(24 * H + 60_000), 409], ["nula", null, 409],
  ["1 h no futuro", ha(-H), 409], ["relógio 1 min adiantado", ha(-60_000), 200],
] as Array<[string, string | null, number]>) {
  t(`janela de 24 h: ${nome} ⇒ ${esperado}`, async () => {
    const c = cenario({ conversa: { phone_key: "37999990000", phone_e164: "+5537999990000", last_inbound_at } });
    igual([(await c.enviar()).status, c.posts.length], [esperado, esperado === 200 ? 1 : 0], nome);
  });
}
t("janela que vence durante o veto ⇒ 409, nada enviado", async () => {
  const real = Date.now;
  const c = cenario({
    conversa: { phone_key: "37999990000", phone_e164: "+5537999990000", last_inbound_at: ha(24 * H - 60_000) },
    veto: () => { Date.now = () => real() + 120_000; return json("livre"); },
  });
  try {
    igual([(await c.enviar()).corpo.error, c.posts.length], ["window_closed", 0], "vencida");
  } finally {
    Date.now = real;
  }
});
t("já enviada e janela fechada depois: o reenvio ouve que já saiu", async () => {
  const conversa: Conversa = { phone_key: "37999990000", phone_e164: "+5537999990000", last_inbound_at: ha(0) };
  const c = cenario({ conversa });
  await c.enviar();
  conversa.last_inbound_at = ha(30 * H);
  const r = await c.enviar();
  igual([r.status, r.corpo.duplicado, c.posts.length], [200, true, 1], "reserva antes da janela");
});
