// Modo CRON da confirmação (confirmacao.ts) e a paridade da régua da edge com a do banco.
import { confirmarNfe, type DepsConfirmacao, type DesfechoDespacho, lerPedidoCron, portaDoCron, type Reserva } from "./confirmacao.ts";
import type { LinhaLedger, OmieCallResult } from "./fluxo.ts";
import { lerResultadoJuiz, type ResultadoJuiz } from "./juiz.ts";
import { confrontarComPretendidos, extrairEstadoConsulta, type ItemOmie, type ItemPretendido } from "./regras.ts";

function igual(a: unknown, b: unknown, msg: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`${msg}\n  esperado: ${jb}\n  obtido:   ${ja}`);
}
const U = (n: number) => `00000000-0000-0000-0000-00000000000${n}`;
const CHAVE = "42261212345678000190550010000955811000955811";
const PEDIDO = { nfeId: U(1), intencaoId: U(2), despacho: U(3) };
const corpo = (info: Record<string, unknown> = {}, cabec: Record<string, unknown> = {}, extra: Record<string, unknown> = {}) => ({
  cabec: { nIdReceb: 777, cChaveNfe: CHAVE, cEtapa: "80", ...cabec },
  infoCadastro: { cRecebido: "S", cCancelada: "N", ...info },
  itensRecebimento: [{
    itensCabec: { nSequencia: 1, nIdProduto: 501, nQtdeNFe: 54, cUnidadeNfe: "L", cIgnorarItem: "N" },
    itensAjustes: { nQtdeRecebida: 3, cUnidade: "UN", cNaoGerarMovEstoque: "N", codigo_local_estoque: 12 },
  }],
  ...extra,
});

function cenario(o: {
  reserva?: Reserva | "erro"; resposta?: OmieCallResult; juiz?: ResultadoJuiz | null | "erro";
  falhaLedger?: (operacao: string) => boolean; tregua?: "ocupada" | "erro"; semCredencial?: boolean; fecharFalha?: boolean;
} = {}) {
  const eventos: string[] = [];
  const ledger: LinhaLedger[] = [];
  const fechos: { desfecho: DesfechoDespacho; erro: string }[] = [];
  const consultas: unknown[] = [];
  const deps: DepsConfirmacao = {
    execucaoId: U(9), inicio: 0, agora: () => new Date(1_000),
    credenciais: () => (o.semCredencial ? null : { appKey: "k", appSecret: "s" }),
    consultarRecebimento: (param, _c, conta) => {
      eventos.push("omie"); consultas.push({ param, conta });
      return Promise.resolve(o.resposta ?? { error: false, data: corpo() });
    },
    repo: {
      reservar: () => {
        eventos.push("reservar");
        if (o.reserva === "erro") return Promise.reject(new Error("rede"));
        return Promise.resolve(o.reserva ?? { ok: true, epoca: 5, tentativa: 2, nIdReceb: 777, chaveAcesso: CHAVE, armazem: "ob" });
      },
      registrar: (l) => {
        if (o.falhaLedger?.(l.operacao)) return Promise.reject(new Error("insert recusado"));
        eventos.push(l.operacao); ledger.push(l); return Promise.resolve();
      },
      treguaReservar: () => {
        eventos.push("tregua");
        return o.tregua === "erro" ? Promise.reject(new Error("rede")) : Promise.resolve({ ok: o.tregua !== "ocupada", esperaMs: 5_000 });
      },
      treguaLiberar: () => { eventos.push("tregua-livre"); return Promise.resolve(true); },
      resolver: () => {
        eventos.push("juiz");
        if (o.juiz === "erro") return Promise.reject(new Error("RCB32"));
        return Promise.resolve(o.juiz !== undefined ? o.juiz : { desfecho: "confirmada", diferencas: [], inconclusivos: [], efetivacaoErro: null });
      },
      fechar: (desfecho, erro) => {
        eventos.push(`fechar:${desfecho}`); fechos.push({ desfecho, erro });
        return o.fecharFalha ? Promise.reject(new Error("rede")) : Promise.resolve(true);
      },
      liberar: () => { eventos.push("liberar"); return Promise.resolve(); },
    },
  };
  return { eventos, ledger, fechos, consultas, rodar: () => confirmarNfe(PEDIDO, deps) };
}

Deno.test("cron: recebida → evidência, juiz, pendência fechada e lock liberado, nesta ordem", async () => {
  const c = cenario();
  const r = await c.rodar();
  igual([r.http, r.body.success, r.body.modo], [200, true, "confirmada"], "resposta");
  igual(c.eventos, ["reservar", "consulta_pendente", "tregua", "omie", "omie_recebida_vista", "tregua-livre", "juiz", "consulta_resolvida", "liberar"], "ordem");
  igual(c.consultas, [{ param: { nIdReceb: 777, cChaveNfe: CHAVE }, conta: "OB" }], "consulta");
  for (const l of c.ledger) igual([l.epoca, l.tentativa, (l.detalhe as Record<string, unknown>).execucao, (l.detalhe as Record<string, unknown>).epoca], [5, 2, U(9), 5], `${l.operacao}: prova de execução`);
});
for (const d of ["divergente", "inconclusiva"] as const) {
  Deno.test(`cron: juiz ${d} → não é sucesso, e o despacho é do banco`, async () => {
    const c = cenario({ juiz: { desfecho: d, diferencas: [], inconclusivos: [], efetivacaoErro: null } });
    const r = await c.rodar();
    igual([r.body.success, r.body.modo, c.fechos.length], [false, d, 0], "resposta");
  });
}
Deno.test("cron: despacho obsoleto → nada consultado, nada fechado, lock não tocado", async () => {
  const c = cenario({ reserva: { ok: false, motivo: "obsoleto" } });
  igual((await c.rodar()).body.modo, "obsoleto", "modo");
  igual(c.eventos, ["reservar"], "só a reserva");
});
Deno.test("cron: lock ocupado → conta sem_verificacao e não libera o lock alheio", async () => {
  const c = cenario({ reserva: { ok: false, motivo: "lock" } });
  await c.rodar();
  igual(c.eventos, ["reservar", "fechar:sem_verificacao"], "eventos");
});
Deno.test("cron: reserva sem resposta → 500, nada consultado (a coleta conta)", async () => {
  const c = cenario({ reserva: "erro" });
  igual((await c.rodar()).http, 500, "http");
  igual(c.eventos, ["reservar"], "eventos");
});
const CLASSES: [string, OmieCallResult, DesfechoDespacho][] = [
  ["aberta", { error: false, data: corpo({ cRecebido: "N" }, { cEtapa: "40" }) }, "nao_recebida"],
  ["etapa 80 sem recebido", { error: false, data: corpo({ cRecebido: "N" }) }, "nao_recebida"],
  ["cancelamento incerto", { error: false, data: corpo({ cCancelada: null }) }, "nao_recebida"],
  ["cancelada", { error: false, data: corpo({ cCancelada: "S" }) }, "cancelada"],
  ["cancelada de outra NF", { error: false, data: corpo({ cCancelada: "S" }, { nIdReceb: 1 }) }, "sem_verificacao"],
  ["chave de outra NF", { error: false, data: corpo({}, { cChaveNfe: CHAVE.replace(/1$/, "2") }) }, "sem_verificacao"],
  ["REDUNDANT", { error: false, data: { faultstring: "ERROR: Consumo redundante detectado. (REDUNDANT)" } }, "sem_verificacao"],
  ["erro de rede", { error: true, data: { message: "timeout" } }, "sem_verificacao"],
];
for (const [nome, resposta, classe] of CLASSES) {
  Deno.test(`cron: ${nome} → ${classe}, sem juiz`, async () => {
    const c = cenario({ resposta });
    await c.rodar();
    igual(c.fechos.map((f) => f.desfecho), [classe], "classe");
    igual(c.eventos.includes("juiz"), false, "juiz");
    // Leitura válida SEMPRE deixa rastro: é ele que interrompe (ou inicia) a contagem dos 60 min da saída.
    const rastro = classe === "cancelada" ? ["omie_cancelada_vista"] : classe === "nao_recebida" ? ["consultar"] : [];
    igual(c.ledger.filter((l) => ["omie_cancelada_vista", "consultar"].includes(l.operacao)).map((l) => l.operacao), rastro, "rastro da leitura");
    igual(c.eventos.slice(-2), ["consulta_resolvida", "liberar"], "fecha a pendência e libera");
  });
}
Deno.test("cron: recebida com resposta recusada → evidência gravada, mas não autoriza o juiz", async () => {
  const c = cenario({ resposta: { error: false, data: corpo({}, {}, { faultstring: "ERROR: Consumo redundante detectado. (REDUNDANT)" }) } });
  await c.rodar();
  igual([c.eventos.includes("omie_recebida_vista"), c.eventos.includes("juiz")], [true, false], "evidência sem juiz");
});
Deno.test("cron: evidência não gravou → para, e a pendência fica ABERTA", async () => {
  const c = cenario({ falhaLedger: (op) => op === "omie_recebida_vista" });
  await c.rodar();
  igual(c.eventos, ["reservar", "consulta_pendente", "tregua", "omie", "tregua-livre", "fechar:sem_verificacao", "liberar"], "eventos");
});
Deno.test("cron: pendência não gravou → o Omie não é consultado", async () => {
  const c = cenario({ falhaLedger: (op) => op === "consulta_pendente" });
  await c.rodar();
  igual(c.eventos, ["reservar", "fechar:sem_verificacao", "liberar"], "eventos");
});
for (const tregua of ["ocupada", "erro"] as const) {
  Deno.test(`cron: trégua ${tregua} → não consulta nem espera`, async () => {
    const c = cenario({ tregua });
    await c.rodar();
    igual([c.consultas.length, c.fechos[0]?.desfecho], [0, "sem_verificacao"], "sem consulta");
  });
}
Deno.test("cron: armazém sem credencial → conta e libera, sem consultar", async () => {
  const c = cenario({ semCredencial: true });
  await c.rodar();
  igual(c.eventos, ["reservar", "fechar:sem_verificacao", "liberar"], "eventos");
});
Deno.test("cron: o banco recusou decidir → o despacho é contado", async () => {
  const c = cenario({ juiz: "erro" });
  igual((await c.rodar()).body.success, false, "não é sucesso");
  igual(c.fechos.map((f) => f.desfecho), ["sem_verificacao"], "contado");
});
Deno.test("cron: posse perdida no juiz → não fecha o despacho de outra execução", async () => {
  const c = cenario({ juiz: null });
  igual([(await c.rodar()).body.modo, c.fechos.length], ["posse_perdida", 0], "resposta");
});
Deno.test("cron: fechar falhou → ainda libera o lock", async () => {
  const c = cenario({ fecharFalha: true, resposta: { error: false, data: corpo({ cRecebido: "N" }) } });
  await c.rodar();
  igual(c.eventos.at(-1), "liberar", "libera");
});

Deno.test("cron: evidência da cancelada leva a identidade", async () => {
  const c = cenario({ resposta: { error: false, data: corpo({ cCancelada: "S" }) } });
  await c.rodar();
  const l = c.ledger.find((x) => x.operacao === "omie_cancelada_vista");
  const d = l?.detalhe as Record<string, unknown>;
  igual([l?.sucesso, d.origem, d.chave, d.nIdReceb, d.recebido], [true, "cron", CHAVE, 777, "S"], "detalhe");
});
for (const [op, info] of [["omie_cancelada_vista", { cCancelada: "S" }], ["consultar", { cRecebido: "N" }]] as const) {
  Deno.test(`cron: ${op} não gravou → sem_verificacao, nunca "${op === "consultar" ? "nao_recebida" : "cancelada"}"`, async () => {
    const c = cenario({ falhaLedger: (o) => o === op, resposta: { error: false, data: corpo(info) } });
    await c.rodar();
    igual(c.fechos.map((f) => f.desfecho), ["sem_verificacao"], "a sequência não pode ficar com um buraco");
  });
}
Deno.test("cron: leitura incompleta → evidência marcada", async () => {
  const c = cenario({ resposta: { error: false, data: { ...corpo(), itensRecebimento: [] } } });
  await c.rodar();
  const d = c.ledger.find((x) => x.operacao === "omie_recebida_vista")?.detalhe as Record<string, unknown>;
  igual([d.leitura_incompleta, d.impressao_versao], [true, 2], "marca");
});

const CORPO_CRON = { origem: "cron", acao: "reconciliar", nfe_recebimento_id: U(1), intencao_id: U(2), despacho: U(3) };
Deno.test("corpo do cron: o que o SQL monta passa; qualquer outra forma não", () => {
  igual(lerPedidoCron(CORPO_CRON), PEDIDO, "corpo do SQL");
  for (const m of [{ acao: "efetivar" }, { acao: "aceitar_divergencia" }, { origem: "tela" }, { despacho: null }, { intencao_id: "x" }, { nfe_recebimento_id: 1 }, { extra: 1 }]) {
    igual(lerPedidoCron({ ...CORPO_CRON, ...m }), null, JSON.stringify(m));
  }
});
Deno.test("porta do cron: sem segredo é 401 e nunca cai no JWT; corpo errado é 400; tela passa direto", () => {
  igual(portaDoCron(CORPO_CRON, () => true), { tipo: "pedido", pedido: PEDIDO }, "cron");
  igual((portaDoCron(CORPO_CRON, () => false) as { http: number }).http, 401, "sem segredo");
  igual((portaDoCron({ ...CORPO_CRON, acao: "efetivar" }, () => false) as { http: number }).http, 401, "segredo antes do corpo");
  igual((portaDoCron({ ...CORPO_CRON, acao: "efetivar" }, () => true) as { http: number }).http, 400, "efetivar");
  for (const c of [{ acao: "efetivar", nfe_recebimento_id: U(1) }, {}, null, [], "cron"]) igual(portaDoCron(c, () => true), null, JSON.stringify(c));
});
Deno.test("juiz: resposta fora do contrato lança, nunca vira confirmada", () => {
  igual(lerResultadoJuiz(null), null, "posse perdida");
  const ok = { desfecho: "confirmada", diferencas: [], inconclusivos: [], efetivacao_erro: null };
  igual(lerResultadoJuiz(ok)?.desfecho, "confirmada", "contrato");
  for (const ruim of [undefined, true, {}, { ...ok, desfecho: "ok" }, { ...ok, diferencas: null }, { ...ok, inconclusivos: [1] }, { ...ok, efetivacao_erro: undefined }]) {
    let msg = "";
    try { lerResultadoJuiz(ruim); } catch (e) { msg = String(e); }
    igual(msg.includes("resposta fora do contrato"), true, JSON.stringify(ruim) ?? "undefined");
  }
});

// Os MESMOS vetores passam pela régua do banco em db/test-recebimento-1-5-c2b-ii-confirmacao.sh (assert Z1).
interface Vetor { nome: string; desfecho: string; pedido: ItemPretendido[]; lido: ItemOmie[]; }
const VETORES: Vetor[] = JSON.parse(await Deno.readTextFile(new URL("./vetores-regua.json", import.meta.url)));
Deno.test("paridade da régua: confirmado na edge se e só se confirmada no banco", () => {
  igual(VETORES.length >= 25, true, "vetores carregados");
  const erros: string[] = [];
  for (const v of VETORES) {
    const est = { ...extrairEstadoConsulta(corpo()), itensOmie: v.lido };
    const r = confrontarComPretendidos(est, { nIdReceb: 777, chaveAcesso: CHAVE, pretendidos: v.pedido, recebido: "S" });
    if (r.confirmado !== (v.desfecho === "confirmada")) erros.push(`${v.nome}: edge ${r.confirmado}, banco ${v.desfecho} (${r.divergencias.join(" | ")})`);
  }
  igual(erros, [], "vetores divergentes");
});
