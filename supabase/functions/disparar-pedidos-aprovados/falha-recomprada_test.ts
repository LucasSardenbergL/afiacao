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

interface Saida { corpo: Record<string, unknown>; status: number; leuItens: boolean; escritas: string[]; log: Record<string, unknown>; perguntas: number; omie: string[]; patch: Record<string, unknown> }

async function clicar(rpc: () => Response, pedido: Record<string, unknown> = {}, extra: Record<string, unknown> = {}, omieResponde: () => Response = () => json({ faultstring: "ERROR: Pedido não cadastrado" }, 500)): Promise<Saida> {
  h.limpar();
  encerrou = [];
  patches = [];
  claims = 0;
  portal = 0;
  const escritas: string[] = [];
  let log: Record<string, unknown> = {};
  let leuItens = false;
  let perguntas = 0;
  const omie: string[] = [];
  let patch: Record<string, unknown> = {};
  h.responderForaDoGate(async (r) => {
    const u = new URL(r.url);
    if (u.hostname.endsWith("omie.com.br")) {
      const c = await r.json();
      omie.push(`${c.call} ${c.param?.[0]?.cCodIntPed ?? ""}`.trim());
      return omieResponde();
    }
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
    if (rota === "rpc/reposicao_encerrar_disparo_sem_po") {
      encerrou.push(await r.json());
      return encerrarResponde();
    }
    if (r.method !== "GET") escritas.push(`${r.method} ${rota}`);
    if (rota === "pedido_compra_sugerido" && r.method === "PATCH") {
      igual(u.searchParams.get("id"), "eq.501", "toda gravação é na linha do pedido clicado");
      const corpo = await r.json();
      const filtros = Object.fromEntries(u.searchParams);
      patches.push({ corpo, filtros });
      if (!aGravacaoCasa(filtros, corpo)) return json([]);
      patch = corpo;
      return json([{ id: 501, ...patch }]);
    }
    if (rota === "pedido_compra_sugerido" && r.method === "GET") {
      if (u.searchParams.get("select") === "disparo_claim_em" && relerFalha) return json({ message: "caiu" }, 500);
      if ((u.searchParams.get("select") ?? "").startsWith("status_envio_portal,portal_protocolo") && preFalha) return json({ message: "caiu" }, 500);
      const linha = { ...PEDIDO, ...pedido, ...((u.searchParams.get("select") ?? "").startsWith("omie_pedido_compra_id,") ? naConfirmacao : {}), ...((u.searchParams.get("select") ?? "").startsWith("status_envio_portal,portal_protocolo") ? noPreEnvio : {}), ...(u.searchParams.get("select") === "status_envio_portal" ? naReleitura : {}) };
      return json((r.headers.get("accept") ?? "").includes("vnd.pgrst.object") ? linha : [linha]);
    }
    if (rota === "empresa_configuracao_custos") return json([{ modo_disparo_pedidos: modoCfg, email_notificacoes: "" }]);
    if (rota === "company_config") {
      return json([{ key: "reposicao_alerta_pedido_valor_minimo", value: "3000" }, { key: "reposicao_alerta_pedido_fornecedor_ilike", value: "%SAYERLACK%" }]);
    }
    // Contagem dos itens (a divisão em lotes): sem o cabeçalho, a edge não sabe o tamanho e não envia.
    if (rota === "pedido_compra_item" && r.method === "HEAD") return new Response(null, { status: 200, headers: { "content-range": "0-0/1" } });
    if (rota === "pedido_compra_item") leuItens = true;
    if (rota.endsWith("/enviar-pedido-portal-sayerlack")) {
      portal++;
      if (fluxo[rota]) return json(fluxo[rota], 202); // o status real do modo async
    }
    if (rota === "rpc/reposicao_claim_disparo") claims++;
    const resposta = fluxo[rota];
    if (resposta !== undefined) return json((r.headers.get("accept") ?? "").includes("vnd.pgrst.object") ? (resposta as unknown[])[0] : resposta);
    return json([]);
  });
  const r = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/disparar-pedidos-aprovados`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
    body: JSON.stringify({ empresa: "OBEN", pedido_id: 501, ...extra }),
  }));
  return { corpo: await r.json(), status: r.status, leuItens, escritas, log, perguntas, omie, patch };
}
let relerFalha = false;
let preFalha = false;
let claims = 0;
/** O que a releitura colada no envio ao portal encontra, quando outro run mudou a linha depois da seleção. */
let noPreEnvio: Record<string, unknown> = {};
let patches: { corpo: Record<string, unknown>; filtros: Record<string, string> }[] = [];
/** O que o WHERE da gravação encontra no banco: false = zero linhas, como quando outro mudou a linha antes. */
let aGravacaoCasa: (filtros: Record<string, string>, corpo: Record<string, unknown>) => boolean = () => true;
/** A linha que a edge relê quando a gravação do desfecho não casou. */
let naConfirmacao: Record<string, unknown> = {};
/** O que o banco responde quando a edge relê só o estado do portal, depois de não conseguir a reserva. */
let naReleitura: Record<string, unknown> = {};
/** Respostas do banco que levam o run até o portal e o IncluirPedCompra; vazio = o pedido para nos itens. */
let fluxo: Record<string, unknown> = {};
let portal = 0;
let modoCfg = "producao";
let encerrou: Record<string, unknown>[] = [];
let encerrarResponde: () => Response = () => json(true);
const CLAIM = { disparo_claim_em: "2026-12-01T12:00:00Z" };
const travado = () => json([{ pedido_id: 501, bloqueado: true, pedidos_novos: [777], skus: ["7614"] }]);
const livre = () => json([{ pedido_id: 501, bloqueado: false, pedidos_novos: [], skus: [] }]);
/** O portal fecha de sábado 12h a segunda 6h (SP). Com o relógio da máquina, os testes que chegam a ele reprovavam no fim de semana. */
const QUARTA = "2026-12-02T13:00:00.000Z"; // 10:00 em SP, portal aberto
const DOMINGO = "2026-12-06T15:00:00.000Z"; // 12:00 em SP, portal fechado
const DateReal = Date;
/** Roda `fn` a partir de `iso`. O relógio ANDA (desloca, não congela): a edge tem esperas com prazo por `Date.now()`. */
async function comRelogio(iso: string, fn: () => Promise<void> | void) {
  const desvio = DateReal.parse(iso) - DateReal.now();
  class DateDeslocado extends DateReal {
    constructor(...a: unknown[]) {
      if (a.length === 0) super(DateReal.now() + desvio);
      else super(...(a as [string]));
    }
    static override now() {
      return DateReal.now() + desvio;
    }
  }
  globalThis.Date = DateDeslocado as DateConstructor;
  try {
    await fn();
  } finally {
    globalThis.Date = DateReal;
  }
}
const teste = (nome: string, fn: () => Promise<void> | void, quando = QUARTA) =>
  Deno.test({ name: `falha recomprada: ${nome}`, fn: () => comRelogio(quando, fn), sanitizeOps: false, sanitizeResources: false });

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

teste("disparo sem desfecho + recomprado: o Omie não confirma ⇒ só consulta, nada criado nem escrito", async () => {
  const s = await clicar(travado, CLAIM);
  igual(new Set(s.omie), new Set(["ConsultarPedCompra AFI-501"]), "só consulta, nunca IncluirPedCompra");
  igual([s.leuItens, s.escritas], [false, []], "pendência intocada");
  igual([s.corpo.disparados, s.corpo.nao_disparados, s.corpo.recompra_com_disparo_pendente, s.corpo.pedidos_novos], [0, 1, 1, [777]], "resposta");
});

teste("disparo sem desfecho + recomprado: o Omie tem o PO ⇒ registra e avisa da compra em dobro", async () => {
  const s = await clicar(travado, CLAIM, {}, () => json({ cabecalho_consulta: { nCodPed: 9001, cNumero: "123" } }));
  igual([s.omie, s.leuItens], [["ConsultarPedCompra AFI-501"], false], "uma consulta, nenhuma criação");
  igual([s.patch.status, s.patch.omie_pedido_compra_id, s.patch.omie_pedido_compra_numero], ["disparado", "9001", "123"], "vínculo gravado");
  igual([s.corpo.disparados, s.corpo.recompra_com_disparo_pendente, s.corpo.pedidos_novos], [1, 1, [777]], "resposta");
  const res = (s.log.metadata as { resultados: { erro: string }[] }).resultados[0];
  igual(res.erro.includes("#777") && res.erro.includes("compra em dobro"), true, "o log diz onde está a outra compra");
  igual("so_consulta" in res, false, "disparo de verdade não se passa por consulta");
});

teste("disparo sem desfecho e SEM recompra ⇒ a recuperação de sempre segue", async () => {
  const s = await clicar(livre, CLAIM);
  igual([s.leuItens, s.corpo.recompra_com_disparo_pendente], [true, 0], "chegou aos itens, como antes");
});

teste("não conseguiu ler se há disparo pendente ⇒ não dispara nem consulta", async () => {
  relerFalha = true;
  try {
    const s = await clicar(travado, CLAIM);
    igual([s.omie, s.leuItens, s.escritas, s.corpo.nao_disparados, s.corpo.recomprado_em_outro_pedido], [[], false, [], 1, 0], "fail-closed");
  } finally {
    relerFalha = false;
  }
});

teste("lerRecompra só libera com a linha do próprio pedido", () => {
  igual(lerRecompra(1, [{ pedido_id: "1", bloqueado: false }]).tipo, "livre", "bigint como texto");
  igual(lerRecompra(1, null).tipo, "nao_conferido", "null");
  igual(lerRecompra(1, [{ pedido_id: 1 }]).tipo, "nao_conferido", "sem o campo");
  igual(lerRecompra(1, [{ pedido_id: 1, bloqueado: null }]).tipo, "nao_conferido", "campo nulo");
  igual(mensagemRecomprado([8, 9], ["A"]).startsWith("Já recomprado no pedido #8, #9 (SKU A)."), true, "mensagem");
});

const negou = () => json({ faultstring: "ERROR: Pedido não cadastrado para o Código de Integração [AFI-501] !" }, 500);
const resultado = (s: Saida) => (s.log.metadata as { resultados: { status_final: string; aviso?: string; erro?: string; so_consulta?: boolean }[] }).resultados[0];

teste("o Omie NEGA o PO ⇒ encerra a pendência consultada e manda cancelar", async () => {
  encerrarResponde = () => json(true);
  const s = await clicar(travado, CLAIM, { so_consulta: true }, negou);
  igual(s.omie, ["ConsultarPedCompra AFI-501"], "só consulta");
  igual(encerrou, [{ p_pedido_id: 501, p_pendente_desde: CLAIM.disparo_claim_em, p_fault: "ERROR: Pedido não cadastrado para o Código de Integração [AFI-501] !" }], "a pendência lida, com a negativa");
  igual([s.leuItens, s.escritas, s.corpo.recomprado_em_outro_pedido, s.corpo.recompra_com_disparo_pendente, s.corpo.nao_disparados], [false, [], 1, 0, 0], "resposta");
  igual(resultado(s).aviso?.includes("cancele este pedido"), true, "o log diz a saída");
});

teste("negou, mas o banco não encerra (prazo) ou a RPC falha ⇒ pendência aberta", async () => {
  for (const [resp, prazo, erro] of [[() => json(false), 1, 0], [() => json({ message: "boom" }, 500), 0, 1], [() => json(null), 0, 1]] as const) {
    encerrarResponde = resp;
    const s = await clicar(travado, CLAIM, { so_consulta: true }, negou);
    igual([s.corpo.nao_disparados, s.corpo.recompra_com_disparo_pendente, s.corpo.recompra_aguarda_prazo, s.corpo.recompra_liberacao_falhou, s.leuItens], [1, 1, prazo, erro, false], "segue pendente, e o erro não se passa por prazo");
    igual(resultado(s).so_consulta, true, "marcado como consulta: é o que tira o desfecho do e-mail de problema");
  }
  encerrarResponde = () => json(true);
});

teste("resposta do Omie que não nega ESTE pedido ⇒ não encerra", async () => {
  for (const omie of [() => json({ faultstring: "ERROR: Pedido não cadastrado" }, 500), () => json({}), () => new Response("fora do ar", { status: 502 })]) {
    const s = await clicar(travado, CLAIM, { so_consulta: true }, omie);
    igual([encerrou, s.corpo.nao_disparados], [[], 1], "sem prova, nada muda");
  }
});

teste("só consulta: a recompra sumiu entre a tela e o clique ⇒ não vira disparo", async () => {
  for (const pedido of [{}, { status: "aprovado_aguardando_disparo" }]) {
    const s = await clicar(livre, pedido, { so_consulta: true });
    igual([s.leuItens, s.omie, s.escritas, s.corpo.consulta_sem_recompra, s.corpo.nao_disparados], [false, [], [], 1, 0], "nada enviado");
  }
});

teste("v1.29: falha sem desfecho e SEM recompra: o Omie nega ⇒ encerra, sem disparar", async () => {
  encerrarResponde = () => json(true);
  const s = await clicar(livre, CLAIM, { so_consulta: true }, negou);
  igual([s.omie, encerrou.length, encerrou[0]?.p_pendente_desde], [["ConsultarPedCompra AFI-501"], 1, CLAIM.disparo_claim_em], "consultou e encerrou a pendência lida");
  igual([s.leuItens, s.escritas, s.corpo.disparo_encerrado_sem_po, s.corpo.disparo_sem_desfecho, s.corpo.nao_disparados, s.corpo.recomprado_em_outro_pedido], [false, [], 1, 0, 0, 0], "resposta");
});

teste("v1.29: sem recompra e o Omie tem o PO ⇒ registra, sem alarme de compra em dobro", async () => {
  const s = await clicar(livre, CLAIM, { so_consulta: true }, () => json({ cabecalho_consulta: { nCodPed: 9001, cNumero: "123" } }));
  igual([s.omie, s.patch.status, s.patch.omie_pedido_compra_numero, s.corpo.disparados, s.leuItens], [["ConsultarPedCompra AFI-501"], "disparado", "123", 1, false], "vínculo gravado");
  igual(String(s.patch.omie_pedido_compra_id), "9001", "id gravado");
  // um a um: dentro de um array, o igual() lê campo ausente como null
  igual([s.patch.disparo_claim_em === null, s.patch.disparo_claim_por === null], [true, true], "pendência limpa");
  igual(resultado(s).erro, undefined, "não há problema a relatar");
});

teste("v1.29: sem recompra e sem veredito, prazo ou erro ⇒ nada muda, e nunca cria", async () => {
  const mudo = await clicar(livre, CLAIM, { so_consulta: true }, () => new Response("fora do ar", { status: 502 }));
  igual([encerrou, mudo.corpo.disparo_sem_desfecho, mudo.corpo.nao_disparados, mudo.escritas], [[], 1, 1, []], "sem prova");
  for (const [resp, prazo, erro] of [[() => json(false), 1, 0], [() => json({ message: "boom" }, 500), 0, 1]] as const) {
    encerrarResponde = resp;
    const s = await clicar(livre, CLAIM, { so_consulta: true }, negou);
    igual([s.corpo.disparo_sem_desfecho, s.corpo.recompra_aguarda_prazo, s.corpo.recompra_liberacao_falhou, s.leuItens], [1, prazo, erro, false], "pendência aberta");
  }
  encerrarResponde = () => json(true);
  relerFalha = true;
  try {
    const s = await clicar(livre, CLAIM, { so_consulta: true }, negou);
    igual([s.omie, encerrou, s.leuItens, s.corpo.nao_disparados], [[], [], false, 1], "releitura falhou: não consulta nem encerra");
  } finally {
    relerFalha = false;
  }
});

teste("só consulta alcança a recusa definitiva do portal, que o disparo barra antes", async () => {
  const recusado = { ...CLAIM, fornecedor_nome: "RENNER SAYERLACK S/A", status_envio_portal: "erro_nao_retentavel" };
  igual((await clicar(travado, recusado, { so_consulta: true }, negou)).corpo.recomprado_em_outro_pedido, 1, "encerrou");
  const s = await clicar(travado, recusado, {}, negou);
  igual([s.omie, encerrou], [[], []], "sem o modo, para na recusa");
});

teste("só consulta sem pedido ⇒ 400, nunca o lote do dia", async () => {
  for (const pedido_id of [null, 0, "x"]) {
    const s = await clicar(livre, {}, { pedido_id, so_consulta: true });
    igual([s.status, s.leuItens, s.omie], [400, false, []], "recusou");
  }
});

// v1.24: a recompra pode nascer DEPOIS da conferência do início do run. A trava é refeita colada em cada efeito irreversível.
const ATE_O_FIM: Record<string, unknown> = {
  pedido_compra_item: [{ id: 1, pedido_id: 501, sku_codigo_omie: "7614", sku_descricao: "TINTA", qtde_final: 2, qtde_sugerida: 2, preco_unitario: 50, valor_linha: 100 }],
  fornecedor_omie_cache: [{ omie_codigo_cliente_fornecedor: 9, razao_social_omie: "FORN F", cnpj: null }],
  "rpc/reposicao_claim_disparo": { claimed: true, desde: QUARTA },
  "rpc/iniciar_envio_portal_pre_claim": true,
  sync_state: [{ status: "complete", last_sync_at: QUARTA }],
  "/functions/v1/enviar-pedido-portal-sayerlack": { accepted: true, pedido_ids: [501] },
};
const SAYERLACK = { fornecedor_nome: "RENNER SAYERLACK S/A", valor_total: 5000 };
/** A n-ésima pergunta da trava em diante responde `depois`; antes, livre. */
const mudaNa = (n: number, depois: () => Response) => {
  let i = 0;
  return () => (++i >= n ? depois() : livre());
};
const CONDICAO = { condicao_pagamento_codigo: "000", condicao_pagamento_descricao: "A vista", num_parcelas: 1, dias_parcelas: [0] };
async function ateOFim(rpc: () => Response, pedido: Record<string, unknown> = {}) {
  fluxo = ATE_O_FIM;
  try {
    return await clicar(rpc, { ...CONDICAO, ...pedido }, {}, () => json({ nCodPed: 9001, cNumero: "123" }));
  } finally {
    fluxo = {};
  }
}

teste("v1.24 CONTROLE: sem recompra, o run chega ao IncluirPedCompra e ao portal", async () => {
  const s = await ateOFim(livre);
  igual([s.omie.filter((c) => c.startsWith("IncluirPedCompra")).length, s.corpo.disparados, s.perguntas], [1, 1, 2], "criou o PO, com a trava refeita");
  const p = await ateOFim(livre, SAYERLACK);
  igual([portal, p.corpo.aguardando_portal_sayerlack, p.omie], [1, 1, []], "enviou ao portal");
});

/** O portal responde 202 com `corpo`; `naReserva` é o que a trava diz quando é refeita depois da recusa. */
async function comPortal(corpo: unknown, naReserva: () => Response = livre, preClaim = true) {
  fluxo = { ...ATE_O_FIM, "/functions/v1/enviar-pedido-portal-sayerlack": corpo, "rpc/iniciar_envio_portal_pre_claim": preClaim };
  try {
    return await clicar(mudaNa(3, naReserva), SAYERLACK);
  } finally {
    fluxo = {};
  }
}
const naoIniciou = (s: Saida) => [s.corpo.aguardando_portal_sayerlack, s.corpo.nao_disparados, s.escritas.filter((e) => e === "PATCH pedido_compra_sugerido").length];

teste("v1.26: reserva vazia sem recompra = não disparado, sem gravar 'envio iniciado'", async () => {
  igual(naoIniciou(await comPortal({ accepted: true, pedido_ids: [], ja_em_voo: 1 })), [0, 1, 0], "resposta da edge anterior");
  igual(naoIniciou(await comPortal({ accepted: false, pedido_ids: [], nao_reservados: [501] })), [0, 1, 0], "resposta nova");
  igual(naoIniciou(await comPortal({ accepted: true, pedido_ids: [999] })), [0, 1, 0], "reservou OUTRO pedido");
  igual(naoIniciou(await comPortal({ accepted: true })), [0, 1, 0], "sem a lista não há prova");
  igual(portal, 1, "o portal foi chamado uma vez em cada");
  const motivos = (await comPortal({ accepted: false, pedido_ids: [] })).corpo.motivos_nao_disparados as string[];
  igual([motivos.length, motivos[0].startsWith("O portal não reservou este pedido")], [1, true], "a tela recebe o motivo");
});

teste("v1.26: reserva vazia porque recompraram no meio = diz qual pedido recomprou", async () => {
  const s = await comPortal({ accepted: false, pedido_ids: [] }, travado);
  igual([s.corpo.recomprado_em_outro_pedido, s.corpo.pedidos_novos, s.corpo.aguardando_portal_sayerlack], [1, [777], 0], "recomprado");
});

teste("v1.26: pré-claim perdido não vira 'envio iniciado' nem chama o portal", async () => {
  const s = await comPortal({ accepted: true, pedido_ids: [501] }, livre, false);
  igual([...naoIniciou(s), portal], [0, 1, 0, 0], "não disparado");
});

teste("v1.26: outro disparo reservou primeiro = envio em curso, sem problema e sem gravar", async () => {
  naReleitura = { status_envio_portal: "enviando_portal" };
  try {
    igual(naoIniciou(await comPortal({ accepted: false, pedido_ids: [] })), [1, 0, 0], "perdeu a reserva");
    igual(naoIniciou(await comPortal({ accepted: true, pedido_ids: [501] }, livre, false)), [1, 0, 0], "perdeu o pré-claim");
    igual((await comPortal({ accepted: false, pedido_ids: [] }, travado)).corpo.recomprado_em_outro_pedido, 1, "a recompra continua mandando");
  } finally {
    naReleitura = {};
  }
});

teste("v1.26: clique em pedido já em envio não renova o relógio do watchdog", async () => {
  const s = await ateOFim(livre, { ...SAYERLACK, status_envio_portal: "enviando_portal" });
  igual([...naoIniciou(s), portal], [1, 0, 0, 0], "em curso, sem PATCH e sem chamar o portal");
});

teste("v1.27: clique em pedido com resultado incerto registra o motivo e não renova o relógio dos 15 min", async () => {
  for (const status_envio_portal of ["indeterminado_requer_conciliacao", "aceito_portal_sem_protocolo"]) {
    const s = await ateOFim(livre, { ...SAYERLACK, status_envio_portal });
    igual([portal, s.patch.canal_usado, "atualizado_em" in s.patch, s.corpo.portal_requer_conciliacao], [0, "portal_sayerlack", false, 1], status_envio_portal);
  }
});

teste("v1.26 CONTROLE: com o próprio pedido reservado, o envio é registrado", async () => {
  const s = await comPortal({ accepted: true, pedido_ids: ["501"] });
  igual(naoIniciou(s).slice(0, 2), [1, 0], "aguardando o portal");
  igual(s.patch.canal_usado, "portal_sayerlack", "gravou o envio");
});

teste("portal fechado (domingo): o mesmo run não chama o portal nem abre o pré-claim", async () => {
  const s = await ateOFim(livre, SAYERLACK);
  igual([portal, s.escritas.includes("POST rpc/iniciar_envio_portal_pre_claim"), s.omie, s.corpo.portal_fechado], [0, false, [], 1], "nada enviado, e o motivo é o portal fechado");
}, DOMINGO);

teste("v1.24: recomprado entre o início e o Omie ⇒ nada criado, sem claim", async () => {
  const s = await ateOFim(mudaNa(2, travado));
  igual([s.omie, s.escritas.includes("POST rpc/reposicao_claim_disparo"), s.perguntas], [[], false, 2], "parou antes do claim");
  igual([s.corpo.recomprado_em_outro_pedido, s.corpo.pedidos_novos, s.corpo.disparados, s.corpo.falhas], [1, [777], 0, 0], "resposta");
  igual(s.escritas.some((e) => e.startsWith("PATCH")), false, "a linha não é regravada");
});

teste("v1.24: recomprado entre o início e o portal ⇒ o portal não é chamado", async () => {
  const s = await ateOFim(mudaNa(2, travado), SAYERLACK);
  igual([portal, s.escritas.includes("POST rpc/iniciar_envio_portal_pre_claim"), s.omie], [0, false, []], "parou antes do pré-claim");
  igual(s.corpo.recomprado_em_outro_pedido, 1, "resposta");
});

teste("v1.24: retomada de pendência antiga, recomprada no meio ⇒ só consulta, nunca cria", async () => {
  const s = await ateOFim(mudaNa(2, travado), CLAIM);
  igual([s.omie, s.corpo.recompra_com_disparo_pendente], [["ConsultarPedCompra AFI-501"], 1], "consultou e registrou o que existia");
});

teste("v1.24: a segunda conferência falha ⇒ não cria (fail-closed)", async () => {
  for (const depois of [() => json({ message: "boom" }, 500), () => json([])]) {
    const s = await ateOFim(mudaNa(2, depois));
    igual([s.omie, s.corpo.nao_disparados, s.corpo.disparados], [[], 1, 0], "sem prova, não dispara");
  }
});

const APROVADO = { status: "aprovado_aguardando_disparo" };
teste("v1.25: pedido aprovado segue até o Omie; quem confirma que ele não falhou é o banco", async () => {
  const s = await ateOFim(livre, APROVADO);
  igual([s.perguntas, s.corpo.disparados], [1, 1], "uma pergunta, colada no Omie");
});

teste("v1.25: lido como aprovado, falhou por outro disparo e foi recomprado ⇒ nada criado", async () => {
  const s = await ateOFim(travado, APROVADO);
  igual([s.omie, s.escritas.includes("POST rpc/reposicao_claim_disparo"), s.corpo.disparados], [[], false, 0], "o status velho não libera o Omie");
  igual([s.corpo.recomprado_em_outro_pedido, s.corpo.pedidos_novos], [1, [777]], "resposta");
  const p = await ateOFim(travado, { ...APROVADO, ...SAYERLACK });
  igual([portal, p.corpo.recomprado_em_outro_pedido], [0, 1], "nem o portal");
});

const COM_PROTOCOLO = { ...SAYERLACK, portal_protocolo: "123456", status_envio_portal: "sucesso_portal", condicao_origem: "portal" };
teste("v1.25: Sayerlack com protocolo: livre cria o PO sem reenviar ao portal; banco sem resposta não cria", async () => {
  const s = await ateOFim(livre, COM_PROTOCOLO);
  igual([s.omie.filter((c) => c.startsWith("IncluirPedCompra")).length, portal, s.perguntas], [1, 0, 3], "PO criado na terceira pergunta");
  const f = await ateOFim(mudaNa(3, () => json({ message: "boom" }, 500)), COM_PROTOCOLO);
  igual([f.omie, f.corpo.nao_disparados], [[], 1], "a terceira pergunta também é fail-closed");
  igual((resultado(f) as { protocolo_portal?: string }).protocolo_portal, "123456", "o log leva o protocolo da fábrica");
  igual((resultado(f) as { canal?: string }).canal, "portal_sayerlack", "e o canal de verdade");
});

teste("v1.25: dry_run também cria no Omie, então também é barrado", async () => {
  modoCfg = "dry_run";
  try {
    igual((await ateOFim(livre)).omie.filter((c) => c.startsWith("IncluirPedCompra")).length, 1, "controle: dry_run cria");
    const s = await ateOFim(mudaNa(2, travado));
    igual([s.omie, resultado(s).status_final], [[], "recomprado_em_outro_pedido"], "barrado");
    igual((resultado(s) as { canal?: string }).canal, "DRY_RUN_OMIE_APENAS", "o log diz que era simulação");
  } finally {
    modoCfg = "producao";
  }
});

teste("v1.25: PO achado na consulta guarda quem liberou o mínimo", async () => {
  const achou = () => json({ cabecalho_consulta: { nCodPed: 9001, cNumero: "123" } });
  const s = await clicar(travado, { ...CLAIM, override_minimo: true, override_minimo_por: "chefe" }, {}, achou);
  const canal = s.patch.resposta_canal as Record<string, unknown>;
  igual([canal.override_minimo, canal.override_minimo_por], [true, "chefe"], "marca preservada");
  igual("override_minimo" in ((await clicar(travado, CLAIM, {}, achou)).patch.resposta_canal as object), false, "sem liberação, sem marca");
});

const temPo = () => json({ cabecalho_consulta: { nCodPed: 9001, cNumero: "123" } });

teste("v1.29: um re-disparo registrou o PO e avisou o fornecedor durante a consulta ⇒ a conferência não grava por cima", async () => {
  aGravacaoCasa = (f) => !("disparo_claim_em" in f); // a pendência lida não existe mais: só um WHERE sem ela casaria
  try {
    for (const rpc of [livre, travado]) {
      naConfirmacao = { omie_pedido_compra_id: "9001", status: "disparado", disparo_claim_em: null };
      const s = await clicar(rpc, CLAIM, { so_consulta: true }, temPo);
      igual(patches.map((p) => p.filtros.disparo_claim_em), [`eq.${CLAIM.disparo_claim_em}`], "uma tentativa, presa à pendência lida");
      igual([s.patch, s.corpo.disparados, resultado(s).status_final], [{}, 1, "disparado"], "nada sobrescrito; o PO já está registrado");
      igual(s.corpo.disparo_sem_desfecho, 0, "resolvido não sai como pendente");
      naConfirmacao = { omie_pedido_compra_id: "7777", status: "disparado", disparo_claim_em: null };
      const outro = await clicar(rpc, CLAIM, { so_consulta: true }, temPo);
      igual([outro.patch, resultado(outro).status_final], [{}, "disparado_sem_registro"], "outro PO na linha: divergência dita, sem gravar");
    }
  } finally {
    aGravacaoCasa = () => true;
    naConfirmacao = {};
  }
});

/** Pedido que a fábrica já aceitou (protocolo) e cujo disparo ao Omie ficou sem desfecho, com o estado do portal divergente. */
const NA_FABRICA = { ...SAYERLACK, ...CLAIM, portal_protocolo: "55501" };

teste("v1.29: protocolo + disparo pendente com o portal em erro ⇒ fecha o estado e registra no Omie, sem voltar à fábrica", async () => {
  for (const st of ["erro_retentavel", "falha_envio_portal", "pendente_envio_portal", null]) {
    const s = await ateOFim(livre, { ...NA_FABRICA, status_envio_portal: st });
    igual(portal, 0, `${st}: nada enviado à fábrica`);
    const fecho = patches.find((p) => p.corpo.status_envio_portal === "sucesso_portal");
    igual([fecho?.filtros.status_envio_portal, fecho?.filtros.portal_protocolo], [st === null ? "is.null" : `eq.${st}`, "eq.55501"], "fechou só o estado que leu");
    igual([s.omie.filter((c) => c.startsWith("IncluirPedCompra")).length, s.corpo.disparados], [1, 1], "PO registrado");
  }
});

teste("v1.29: o estado do portal mudou no meio ⇒ nem fábrica nem Omie", async () => {
  aGravacaoCasa = (_f, corpo) => corpo.status_envio_portal !== "sucesso_portal";
  try {
    const s = await ateOFim(livre, { ...NA_FABRICA, status_envio_portal: "erro_retentavel" });
    igual([portal, s.omie, s.corpo.nao_disparados, s.corpo.falhas], [0, [], 1, 0], "nada enviado");
  } finally {
    aGravacaoCasa = () => true;
  }
});

teste("v1.29: em voo, em conciliação ou recusado, o protocolo não libera nada", async () => {
  for (const st of ["enviando_portal", "indeterminado_requer_conciliacao", "erro_nao_retentavel"]) {
    const s = await ateOFim(livre, { ...NA_FABRICA, status_envio_portal: st });
    igual([portal, s.omie], [0, []], st);
  }
});

teste("v1.29: não releu a linha antes do portal ⇒ não envia nem escreve (o relógio do watchdog fica)", async () => {
  preFalha = true;
  try {
    const s = await ateOFim(livre, SAYERLACK);
    igual([portal, s.omie, patches, s.corpo.falhas, s.corpo.nao_disparados], [0, [], [], 0, 1], "fail-closed, sem PATCH");
  } finally {
    preFalha = false;
  }
});

teste("v1.29: a conferência limpou a marca no meio do re-disparo ⇒ o protocolo sozinho impede a volta à fábrica", async () => {
  noPreEnvio = { status: "disparado", disparo_claim_em: null };
  fluxo = { ...ATE_O_FIM, "rpc/reposicao_claim_disparo": { claimed: false, motivo: "status disparado" } };
  try {
    const s = await clicar(livre, { ...CONDICAO, ...NA_FABRICA, status_envio_portal: "erro_retentavel" });
    igual([portal, s.omie.filter((c) => c.startsWith("Incluir"))], [0, []], "nem fábrica nem outro PO");
    igual([claims, s.corpo.nao_disparados, s.corpo.falhas], [1, 1, 0], "quem barrou foi o claim, não outro erro");
    igual(patches.filter((p) => p.corpo.status === "falha_envio").length, 0, "não grava falha por cima do disparado");
  } finally {
    noPreEnvio = {};
    fluxo = {};
  }
});

teste("v1.29: domingo, com o portal fechado, o protocolo segue para o Omie", async () => {
  const antes = ATE_O_FIM.sync_state;
  ATE_O_FIM.sync_state = [{ status: "complete", last_sync_at: DOMINGO }]; // a guarda de produto ativo exige catálogo fresco
  try {
    const s = await ateOFim(livre, { ...NA_FABRICA, status_envio_portal: "erro_retentavel" });
    igual([portal, s.corpo.portal_fechado ?? 0, s.corpo.disparados], [0, 0, 1], "não precisa do portal");
  } finally {
    ATE_O_FIM.sync_state = antes;
  }
}, DOMINGO);

teste("v1.29: duplicata no Omie e outro run já registrou e avisou ⇒ a reconciliação não grava por cima", async () => {
  aGravacaoCasa = (f) => !("disparo_claim_em" in f);
  naConfirmacao = { omie_pedido_compra_id: "9001", status: "disparado", disparo_claim_em: null };
  fluxo = ATE_O_FIM;
  let n = 0;
  try {
    const s = await clicar(livre, CONDICAO, {},
      () => n++ === 0 ? json({ faultstring: "ERROR: Pedido já cadastrado para o Código de Integração [AFI-501] !" }, 500) : temPo());
    const rec = patches.filter((p) => (p.corpo.resposta_canal as { reconciliado?: boolean } | undefined)?.reconciliado);
    igual(rec.map((p) => p.filtros.disparo_claim_em), [`eq.${QUARTA}`], "presa à pendência que este run reivindicou");
    igual([s.patch, resultado(s).status_final], [{}, "disparado"], "nada sobrescrito");
  } finally {
    aGravacaoCasa = () => true;
    naConfirmacao = {};
    fluxo = {};
  }
});

teste("v1.29: erro ANTES do claim com 'já cadastrado' no texto ⇒ não reconcilia nem apaga o que outro run gravou", async () => {
  fluxo = { ...ATE_O_FIM, pedido_compra_item: [{ ...(ATE_O_FIM.pedido_compra_item as Record<string, unknown>[])[0], qtde_final: 0, sku_descricao: "PEDIDO JÁ CADASTRADO" }] };
  try {
    const s = await clicar(livre, CONDICAO, {}, temPo);
    igual([claims, s.corpo.falhas], [0, 1], "parou antes do claim, com o erro que é");
    igual(patches.filter((p) => "omie_pedido_compra_id" in p.corpo).length, 0, "nenhum desfecho gravado");
  } finally {
    fluxo = {};
  }
});
