// deno test --no-remote --allow-read=supabase/functions supabase/functions/disparar-pedidos-aprovados/
// HANDLER real com o Supabase simulado: pedido grande da Sayerlack que o banco recusa dividir em lotes.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness({ ...ENV_TESTE, OMIE_OBEN_APP_KEY: "chave-de-teste", OMIE_OBEN_APP_SECRET: "segredo-de-teste" });
await import(new URL("./index.ts?divisao-recusada", import.meta.url).href);

const json = (b: unknown, status = 200, headers: Record<string, string> = {}) =>
  new Response(b === null ? null : JSON.stringify(b), { status, headers: { "content-type": "application/json", ...headers } });
const CLAIM = "2026-12-01T12:00:00Z";
const recusa = (code: string, message = "recusado pelo banco") => () => json({ code, message, details: null, hint: null }, 400);
const negou = () => json({ faultstring: "ERROR: Pedido não cadastrado para o Código de Integração [AFI-700] !" }, 500);
const temPo = () => json({ cabecalho_consulta: { nCodPed: 9001, cNumero: "123" } });

interface Cena {
  split?: () => Response;
  omie?: () => Response;
  encerrar?: () => Response;
  contagem?: () => Response;
  filhos?: () => Response;
  recompra?: Record<string, unknown>;
  pedido?: Record<string, unknown>;
}

/** Dispara o 700 (aprovado, 22 itens, R$ 5.000) e devolve o que saiu para o banco, o Omie e o portal. */
async function disparar(c: Cena) {
  h.limpar();
  const omie: string[] = [], encerrou: unknown[] = [], patches: unknown[] = [], processou: string[] = [];
  let divisoes = 0, portal = 0;
  let log: { metadata?: { resultados?: { pedido_id: number; status_final: string; aviso?: string; erro?: string }[] } } = {};
  h.responderForaDoGate(async (r) => {
    const u = new URL(r.url);
    if (u.hostname.endsWith("omie.com.br")) {
      const corpo = await r.json();
      omie.push(`${corpo.call} ${corpo.param?.[0]?.cCodIntPed ?? ""}`);
      return (c.omie ?? negou)();
    }
    const rota = u.pathname.replace("/rest/v1/", "");
    if (rota === "sync_reprocess_log") {
      log = await r.json();
      return json(null, 201);
    }
    if (rota === "rpc/pedido_compra_split") {
      divisoes++;
      return (c.split ?? recusa("SA011"))();
    }
    if (rota === "rpc/reposicao_encerrar_disparo_sem_po") {
      encerrou.push(await r.json());
      return (c.encerrar ?? (() => json(true)))();
    }
    if (rota.endsWith("/enviar-pedido-portal-sayerlack")) portal++;
    if (rota === "pedido_compra_item") {
      if (r.method === "HEAD") return (c.contagem ?? (() => json(null, 200, { "content-range": "0-21/22" })))();
      processou.push(u.searchParams.get("pedido_id") ?? "");
      return json([]);
    }
    if (rota === "rpc/reposicao_falha_recomprada") return json([{ pedido_id: 700, bloqueado: false, pedidos_novos: [], skus: [], ...c.recompra }]);
    if (rota === "empresa_configuracao_custos") return json([{ modo_disparo_pedidos: "producao", email_notificacoes: "" }]);
    if (rota === "company_config") {
      return json([{ key: "reposicao_alerta_pedido_valor_minimo", value: "3000" }, { key: "reposicao_alerta_pedido_fornecedor_ilike", value: "%SAYERLACK%" }]);
    }
    if (rota === "pedido_compra_sugerido" && r.method === "PATCH") {
      patches.push(await r.json());
      return json([{ id: 700 }]);
    }
    if (rota === "pedido_compra_sugerido" && r.method === "GET") {
      if ((u.searchParams.get("id") ?? "").startsWith("in.")) return (c.filhos ?? (() => json([])))();
      const linha = {
        id: 700, empresa: "OBEN", fornecedor_nome: "RENNER SAYERLACK S/A", grupo_codigo: null, data_ciclo: "2026-12-01", valor_total: 5000, num_skus: 22,
        status: "aprovado_aguardando_disparo", portal_protocolo: null, status_envio_portal: "nao_aplicavel", split_parent_id: null, disparo_claim_em: CLAIM, ...c.pedido,
      };
      return json((r.headers.get("accept") ?? "").includes("vnd.pgrst.object") ? linha : [linha]);
    }
    return json([]);
  });
  const r = await h.handler()(new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/disparar-pedidos-aprovados`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-cron-secret": ENV_TESTE.CRON_SECRET },
    body: JSON.stringify({ empresa: "OBEN", pedido_id: 700 }),
  }));
  const corpo = await r.json();
  const res = log.metadata?.resultados ?? [];
  igual("aviso" in (res[0] ?? {}) && res[0]?.status_final === "nao_disparado", false, "o e-mail só mostra `erro`");
  return { corpo, omie, encerrou, patches, processou, divisoes, portal, desfecho: res.map((x) => x.status_final), motivo: res[0]?.aviso ?? res[0]?.erro ?? "" };
}
/** Nada saiu, nada foi gravado no pedido, e quem disparou sabe o motivo. */
const parado = (s: Awaited<ReturnType<typeof disparar>>, trecho: string) => {
  igual([s.portal, s.patches, s.processou, s.desfecho], [0, [], [], ["nao_disparado"]], `parado: ${trecho}`);
  igual([s.corpo.nao_disparados, s.corpo.disparados, (s.corpo.motivos_nao_disparados as string[])[0]], [1, 0, s.motivo], "a tela recebe o motivo");
  igual(s.motivo.includes(trecho), true, `motivo diz "${trecho}": ${s.motivo}`);
};

const DateReal = Date;
/** Quarta 10:00 em SP: o portal fecha no fim de semana, e o teste não pode depender do dia. */
const teste = (nome: string, fn: () => Promise<void>) =>
  Deno.test({
    name: `divisão recusada: ${nome}`, sanitizeOps: false, sanitizeResources: false,
    fn: async () => {
      const desvio = DateReal.parse("2026-12-02T13:00:00.000Z") - DateReal.now();
      globalThis.Date = class extends DateReal {
        constructor(...a: unknown[]) {
          if (a.length === 0) super(DateReal.now() + desvio);
          else super(...(a as [string]));
        }
        static override now() {
          return DateReal.now() + desvio;
        }
      } as DateConstructor;
      try {
        await fn();
      } finally {
        globalThis.Date = DateReal;
      }
    },
  });

teste("disparo sem resposta, o Omie nega ⇒ encerra a pendência lida e manda disparar de novo", async () => {
  const s = await disparar({});
  parado(s, "Dispare de novo para enviar em lotes");
  igual([s.divisoes, s.omie], [1, ["ConsultarPedCompra AFI-700"]], "só consulta, nunca IncluirPedCompra");
  igual(s.encerrou, [{ p_pedido_id: 700, p_pendente_desde: CLAIM, p_fault: "ERROR: Pedido não cadastrado para o Código de Integração [AFI-700] !" }], "a pendência lida");
});

teste("disparo sem resposta, o Omie TEM o PO ⇒ não envia nem marca disparado", async () => {
  const s = await disparar({ omie: temPo });
  parado(s, "123");
  igual([s.omie, s.encerrou], [["ConsultarPedCompra AFI-700"], []], "a pendência continua aberta");
});

teste("negou, mas o banco não encerra ⇒ a pendência fica, e o motivo diz o prazo", async () => {
  for (const encerrar of [() => json(false), () => json({ message: "caiu" }, 500), () => json(null)]) {
    parado(await disparar({ encerrar }), "Dispare de novo em 15 minutos");
  }
});

teste("consulta sem veredito ⇒ nada muda", async () => {
  for (const omie of [() => json({ faultstring: "ERROR: Pedido não cadastrado" }, 500), () => json({}), () => new Response("fora do ar", { status: 502 })]) {
    const s = await disparar({ omie });
    parado(s, "não confirmou PO");
    igual(s.encerrou, [], "sem prova, não encerra");
  }
});

teste("a pendência sumiu entre a recusa e a releitura ⇒ não consulta nem envia", async () => {
  const s = await disparar({ pedido: { disparo_claim_em: null } });
  parado(s, "não consegui relê-lo");
  igual(s.omie, [], "sem pendência lida, não há o que encerrar");
});

teste("já tem PO ou protocolo, selo divergente ou erro qualquer ⇒ o pedido inteiro NÃO segue", async () => {
  for (const [split, trecho] of [
    [recusa("SA012"), "já tem pedido no Omie ou protocolo"],
    [recusa("SA010", "selo divergente"), "selo divergente"],
    [recusa("57014", "canceling statement"), "canceling statement"],
    [() => json([]), "nenhum lote"],
  ] as const) {
    const s = await disparar({ split });
    parado(s, trecho);
    igual(s.omie, [], "sem consulta");
  }
});

teste("não contou os itens ⇒ não divide nem envia", async () => {
  for (const contagem of [() => json(null, 500), () => json(null, 200)]) {
    const s = await disparar({ contagem });
    parado(s, "não consegui contar os itens");
    igual(s.divisoes, 0, "nem tentou dividir");
  }
});

teste("já recomprado em pedido mais novo ⇒ não divide nem envia, e aponta o pedido novo", async () => {
  const s = await disparar({ split: recusa("SA013"), recompra: { bloqueado: true, pedidos_novos: [800], skus: ["840001"] }, pedido: { disparo_claim_em: null } });
  igual([s.portal, s.patches, s.processou, s.omie, s.desfecho, s.corpo.pedidos_novos], [0, [], [], [], ["recomprado_em_outro_pedido"], [800]], "parado, com o número");
  parado(await disparar({ split: recusa("SA013") }), "isso mudou agora");
});

teste("dividiu e não carregou TODOS os lotes ⇒ nenhum sai, e avisa", async () => {
  for (const vieram of [[], [{ id: 701, empresa: "OBEN", fornecedor_nome: "RENNER SAYERLACK S/A", split_parent_id: 700 }]]) {
    parado(await disparar({ split: () => json([{ filho_id: 701, total: 2 }, { filho_id: 702, total: 2 }]), filhos: () => json(vieram) }), `vieram ${vieram.length} de 2`);
  }
  const um = { id: 701, empresa: "OBEN", fornecedor_nome: "RENNER SAYERLACK S/A", split_parent_id: 700 };
  parado(await disparar({ split: () => json([{ filho_id: 701, total: 2 }]), filhos: () => json([um]) }), "vieram 1 de 2");
  parado(await disparar({ split: () => json([{ filho_id: 701 }]), filhos: () => json({ message: "caiu" }, 500) }), "foi dividido em lotes");
});

teste("controle: portal já tocado, falha de envio, pedido pequeno e divisão aceita seguem para o disparo", async () => {
  const filho = { id: 701, empresa: "OBEN", fornecedor_nome: "RENNER SAYERLACK S/A", valor_total: 5000, status: "aprovado_aguardando_disparo", split_parent_id: 700 };
  for (const [cena, divisoes, processado] of [
    [{ split: recusa("SA009") }, 1, "eq.700"],
    [{ pedido: { status: "falha_envio" } }, 0, "eq.700"],
    [{ contagem: () => json(null, 200, { "content-range": "0-19/20" }) }, 0, "eq.700"],
    [{ split: () => json([{ filho_id: 701, total: 1 }]), filhos: () => json([filho]) }, 1, "eq.701"],
  ] as [Cena, number, string][]) {
    const s = await disparar(cena);
    igual([s.divisoes, s.processou[0]], [divisoes, processado], "chegou aos itens");
  }
});
