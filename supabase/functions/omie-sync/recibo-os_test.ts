// Testa o CÓDIGO REAL de recibo-os.ts no runtime real (Deno), com um ERP SIMULADO que retém a OS por chave mesmo
// quando a resposta se perde, e um banco simulado (recibo + espelho + reserva + orders). Conta OS, HTTP, despachos.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-sync/recibo-os_test.ts
import type { LinhaRecibo, ReciboEnvio } from "../_shared/recibo-conta.ts";
import {
  aplicarReciboNoPayload,
  type ConfirmacaoOsArgs,
  conferirParcelasOs,
  type DepsRegistroLocalOs,
  type DepsReciboOs,
  apagarRegistroLocal,
  enviarOsPorRecibo,
  excluirOsDoRecibo,
  excluirOsLegada,
  provaDaExclusaoOs,
  itensDoRecibo,
  itensOsConferemComRecibo,
  registrarLocalOs,
  servicosDoRecibo,
  validarReciboOs,
} from "./recibo-os.ts";
import { OsAcaoNoOmieError } from "./os-idempotente.ts";

function assertEq(a: unknown, b: unknown, msg: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`FALHOU: ${msg} — esperado ${jb}, veio ${ja}`);
}
async function lancaCom(f: () => Promise<unknown>, marca: string, msg: string): Promise<unknown> {
  try {
    await f();
  } catch (e) {
    const m = e instanceof Error ? e.message : String(e);
    if (!m.includes(marca)) throw new Error(`FALHOU: ${msg} — lançou outra coisa: ${m}`);
    return e;
  }
  throw new Error(`FALHOU: ${msg} — não lançou`);
}

const CHAVE = "OS_82d8c002791d3a6a147305";
const ORDER = "00000000-0000-0000-0000-000000000001";
const S = (codigo: string | null, quantidade: number, unitario: number | null, descricao: string | null = null, desconto = 0): LinhaRecibo => ({
  codigo, descricao, quantidade, unitario, desconto, cor: null, x: {},
});
function recibo(linhas: LinhaRecibo[], total: string | null, extra: Partial<ReciboEnvio> = {}): ReciboEnvio {
  return {
    id: "rec-os", rascunho_id: ORDER, account: "afiacao", seq: 1, estado: "aberta", versao: 1, chave_externa: CHAVE,
    sales_order_id: null, os_order_id: ORDER, cliente_conta: 555, linhas, condicoes: {},
    marca: "r1:x", total_enviado: total, total_completo: total !== null, erp_id: null, titular_user_id: "tit-A",
    vendedor_id: "vend-1", despachos: 0, ...extra,
  };
}
// O payload como a edge monta: o legado (com as parcelas do CORPO) e o recibo por cima.
const AGORA = new Date("2026-12-04T15:00:00Z");
function payloadDe(r: ReciboEnvio, opts: { cliente?: number; chave?: string; parcelasDoCorpo?: unknown[] } = {}) {
  const base: Record<string, unknown> = {
    Cabecalho: { cCodIntOS: opts.chave ?? r.chave_externa, nCodCli: opts.cliente ?? 555, cEtapa: "10", nQtdeParc: 2 },
    ServicosPrestados: [{ lixo: true }],
    Parcelas: opts.parcelasDoCorpo ?? [{ nParcela: 1, nValor: 150 }, { nParcela: 2, nValor: 150 }],
  };
  return aplicarReciboNoPayload(base, r, AGORA);
}

type Modo = "ok" | "perde_resposta" | "falha_antes" | "eco_ruim";
interface Os { nCodOS: number; cNumOS: string; nCodCli: number; servicos: unknown[]; total: number; cancelada: string; parcelas: unknown[]; nQtdeParc: unknown; chave: string }

const AUSENTE = () => Promise.reject(new Error("Ordem de Serviço não cadastrada"));

function simulador(opts: { modos?: Modo[]; total?: number; numero?: string } = {}) {
  const modos = [...(opts.modos ?? ["ok"])];
  const oss = new Map<string, Os>();
  const despachos: Array<{ id: string; desfecho: string | null }> = [];
  const confirmacoes: ConfirmacaoOsArgs[] = [];
  let http = 0, seq = 7000;
  const estado = { relido: null as ReciboEnvio | null, pidReserva: null as number | null, confirmacaoReserva: null as Date | null };
  const resposta = (os: Os) => ({
    Cabecalho: { nCodOS: os.nCodOS, cNumOS: os.cNumOS, cCodIntOS: os.chave, nCodCli: os.nCodCli, nValorTotal: os.total, nQtdeParc: os.nQtdeParc },
    ServicosPrestados: os.servicos,
    Parcelas: os.parcelas,
    InfoCadastro: { cCancelada: os.cancelada },
  });
  const deps: DepsReciboOs & { falharRegistro?: boolean; consultaFalha?: boolean } = {
    registrarDespacho: () => {
      if (deps.falharRegistro) return Promise.reject(new Error("registrar_despacho falhou (banco fora)"));
      despachos.push({ id: `d${despachos.length + 1}`, desfecho: null });
      return Promise.resolve(`d${despachos.length}`);
    },
    concluirDespacho: (id, d) => {
      const x = despachos.find((y) => y.id === id);
      if (x && x.desfecho === null) x.desfecho = d;
      return Promise.resolve();
    },
    ultimoDespacho: () => Promise.resolve(despachos.length ? despachos[despachos.length - 1].id : null),
    instantesDosDespachos: () => Promise.resolve(despachos.map(() => AGORA)),
    confirmacaoDaReserva: () => Promise.resolve(estado.confirmacaoReserva),
    // O banco: o recibo passado, com o PID da última confirmação (outra aba pode ter vinculado).
    releRecibo: () => {
      const r = estado.relido!;
      const c = confirmacoes[confirmacoes.length - 1];
      return Promise.resolve(c ? { ...r, erp_id: c.p_erp_id, estado: "despachada" } : r);
    },
    pidDaReserva: () => Promise.resolve(estado.pidReserva),
    osExcluida: () => Promise.resolve(false),
    incluirOS: (payload) => {
      http++;
      const modo = modos.shift() ?? "ok";
      const cab = payload.Cabecalho as { cCodIntOS: string; nCodCli: number; nQtdeParc: unknown };
      if (modo === "falha_antes") return Promise.reject(new Error("Omie fora do ar"));
      // O texto da duplicidade da OS é desconhecido: qualquer fault.
      if (oss.has(cab.cCodIntOS)) return Promise.reject(new Error("SOAP-ERROR: código de integração repetido"));
      const os = {
        nCodOS: ++seq, cNumOS: opts.numero ?? String(seq), nCodCli: cab.nCodCli, servicos: payload.ServicosPrestados as unknown[],
        total: opts.total ?? 20.24, cancelada: "N", parcelas: (payload.Parcelas as unknown[] | undefined) ?? [], nQtdeParc: cab.nQtdeParc,
        chave: cab.cCodIntOS,
      };
      oss.set(cab.cCodIntOS, os);
      if (modo === "perde_resposta") return Promise.reject(new Error("timeout: resposta do IncluirOS perdida"));
      if (modo === "eco_ruim") return Promise.resolve({ nCodOS: os.nCodOS });
      return Promise.resolve({ nCodOS: os.nCodOS, cNumOS: os.cNumOS, cCodIntOS: cab.cCodIntOS });
    },
    consultarOS: (chave) => {
      if (deps.consultaFalha) return Promise.reject(new Error("Omie fora do ar na consulta"));
      const os = oss.get(chave);
      return os ? Promise.resolve(resposta(os)) : AUSENTE();
    },
    consultarOSPorPid: (pid) => {
      if (deps.consultaFalha) return Promise.reject(new Error("Omie fora do ar na consulta"));
      const os = [...oss.values()].find((o) => o.nCodOS === pid);
      return os ? Promise.resolve(resposta(os)) : AUSENTE();
    },
    osAusente: (e) => /n[aã]o cadastrad/i.test(e instanceof Error ? e.message : String(e)),
    confirmarRecibo: (a) => {
      const ja = confirmacoes.some((c) => c.p_recibo_id === a.p_recibo_id && c.p_prova.veredito_local !== "pendente");
      confirmacoes.push(a);
      const x = despachos.find((y) => y.id === a.p_despacho_id);
      if (x && x.desfecho === null) x.desfecho = a.p_desfecho;
      return Promise.resolve({
        ok: true, estado: a.p_prova.veredito_local === "pendente" ? "despachada" : String(a.p_prova.veredito_local),
        erp_numero: a.p_erp_numero, valor_observado: a.p_valor_observado, ja_resolvida: ja,
      });
    },
  };
  return { deps, oss, despachos, confirmacoes, http: () => http, estado };
}

function enviar(s: ReturnType<typeof simulador>, r: ReciboEnvio, payload = payloadDe(r)) {
  if (s.estado.relido === null) s.estado.relido = r;
  return enviarOsPorRecibo(s.deps, { recibo: r, payload, agora: AGORA });
}

/** O recibo como o banco o devolve DEPOIS de uma confirmação (o próximo reenvio lê este). */
function depois(r: ReciboEnvio, c: ConfirmacaoOsArgs, estado: string): ReciboEnvio {
  return { ...r, estado, erp_id: c.p_erp_id, erp_numero: c.p_erp_numero, ...({ valor_observado: c.p_valor_observado } as object), despachos: 1 };
}

/** RPC gravar_local_os_recibo simulada: só REGISTRA o que a edge manda e devolve o total do banco. A semântica (PID,
 *  número, total e dono lidos do recibo sob lock, carimbo (seq, versao), recusas, lápide) é do SQL e está provada em
 *  PG17 com falsificação: db/test-os-recibo-local.sh (G2-G10, X4, S1, S2). Simular aqui seria duplicar a regra. */
function bancoLocal(total = 30, estado = "confirmada", numero = "00030") {
  const chamadas: Array<{ orderId: string; reciboId: string; pedido: Record<string, unknown>; payload: Record<string, unknown> | null }> = [];
  const deps: DepsRegistroLocalOs = {
    gravarLocal: (a) => {
      chamadas.push(a);
      return Promise.resolve({ total, estado, numero });
    },
  };
  return { deps, chamadas };
}

const DOIS = [S("501", 2, 10.121)];
const TRINTA = [S("501", 1, 30)];

Deno.test("OS feliz: 1 OS, valor LIDO do ERP (20,24 = 2×10,121 arredondado por linha)", async () => {
  const s = simulador({ total: 20.24 });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviar(s, r0);
  assertEq([s.oss.size, s.despachos.length, r.veredito_local, s.confirmacoes[0].p_valor_observado, r.primeiro], [1, 1, "confirmada", "20.24", true], "confirmada");
});

Deno.test("OS: resposta perdida → consulta pela chave reconcilia na MESMA chamada (1 OS)", async () => {
  const s = simulador({ modos: ["perde_resposta"], total: 20.24 });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviar(s, r0);
  assertEq([s.oss.size, r.reconciliada, s.confirmacoes[0].p_desfecho, r.estado, r.primeiro], [1, true, "duplicidade", "confirmada", true], "reconcilia — a 1ª vinculação manda o e-mail");
});

Deno.test("OS: falha sem OS no Omie → relança o erro ORIGINAL, despacho fecha como transporte, nada confirmado", async () => {
  const s = simulador({ modos: ["falha_antes"] });
  const r0 = recibo(DOIS, "20.24");
  await lancaCom(() => enviar(s, r0), "Omie fora do ar", "erro original");
  assertEq([s.despachos[0].desfecho, s.confirmacoes.length], ["erro_transporte", 0], "transporte");
});

Deno.test("OS: eco sem chave na inclusão → consulta comprova e reconcilia (nunca confia no 200 incompleto)", async () => {
  const s = simulador({ modos: ["eco_ruim"], total: 20.24 });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviar(s, r0);
  assertEq([s.oss.size, r.reconciliada], [1, true], "reconciliada pela consulta");
});

Deno.test("OS: duplicidade CANCELADA → nada confirmado, despacho fecha como duplicidade", async () => {
  const s = simulador({ modos: ["perde_resposta", "ok"] });
  const r0 = recibo(DOIS, "20.24");
  s.deps.consultaFalha = true;
  await lancaCom(() => enviar(s, r0), "timeout", "1ª sem prova");
  s.deps.consultaFalha = false;
  s.oss.get(CHAVE)!.cancelada = "S";
  await lancaCom(() => enviar(s, { ...r0, estado: "despachada" }, payloadDe(r0)), "CANCELADA", "cancelada");
  assertEq([s.confirmacoes.length, s.despachos[1].desfecho], [0, "duplicidade"], "a 2ª não confirmou");
});

Deno.test("OS: falha ao gravar o despacho → zero chamadas externas", async () => {
  const s = simulador();
  s.deps.falharRegistro = true;
  const r0 = recibo(DOIS, "20.24");
  await lancaCom(() => enviar(s, r0), "registrar_despacho", "despacho");
  assertEq(s.http(), 0, "nenhum IncluirOS");
});

Deno.test("OS parcialmente a orçar: confere as linhas, mas NUNCA confirmada (pendente)", async () => {
  const L = [S("501", 2, 10.121), S(null, 1, null, "Faca especial")];
  const s = simulador({ total: 20.24 });
  const r0 = recibo(L, null);
  const r = await enviar(s, r0);
  assertEq([r.veredito_local, r.estado], ["pendente", "despachada"], "a orçar fica pendente");
});

Deno.test("OS: valor do ERP ≠ recibo → divergente (o enviado nunca é o confirmado)", async () => {
  const s = simulador({ total: 20.25 });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviar(s, r0);
  assertEq(r.veredito_local, "divergente", "divergente");
});

Deno.test("OS: consulta pós-criação falha → PID gravado, pendente", async () => {
  const s = simulador();
  const incluir = s.deps.incluirOS;
  s.deps.incluirOS = async (p) => {
    const r = await incluir(p);
    s.deps.consultaFalha = true;
    return r;
  };
  const r0 = recibo(DOIS, "20.24");
  const r = await enviar(s, r0);
  assertEq([r.veredito_local, s.confirmacoes[0].p_valor_observado, s.confirmacoes[0].p_erp_id > 0], ["pendente", null, true], "pendente com PID");
});

Deno.test("OS: payload com chave ou cliente ≠ recibo recusa antes do despacho", async () => {
  const s = simulador();
  const r0 = recibo(DOIS, "20.24");
  await lancaCom(() => enviar(s, r0, payloadDe(r0, { chave: "OS_outra" })), "chave do recibo", "chave");
  await lancaCom(() => enviar(s, r0, payloadDe(r0, { cliente: 999 })), "cliente do recibo", "cliente");
  assertEq([s.despachos.length, s.http()], [0, 0], "nada");
});

Deno.test("OS: número comercial da consulta ('00903') quando a inclusão não traz", async () => {
  const s = simulador({ modos: ["eco_ruim"], total: 20.24, numero: "00903" });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviar(s, r0);
  assertEq([r.cNumOS, s.confirmacoes[0].p_erp_numero], ["00903", "00903"], "número da consulta");
});

Deno.test("serviços do recibo: avulso de R$ 30 vai com 30 (não 0); cadastrado sem preço omite; 0 congelado vai 0; desconto vai", () => {
  const sv = servicosDoRecibo([S(null, 1, 30, "Faca especial"), S("501", 2, null), S("502", 1, 10.121), S("503", 1, 0), S("504", 1, 30, null, 1)]);
  assertEq(
    [sv[0].nValUnit, sv[0].cDescServ, "nValUnit" in sv[1], sv[2].nValUnit, sv[3].nValUnit, sv[4].nValorDesconto, sv[4].cTpDesconto],
    [30, "Faca especial", false, 10.121, 0, 1, "V"],
    "unitários e desconto congelados",
  );
});

// ── Codex r2 #1: parcelas pelo total CONGELADO ──────────────────────────────────────────────────────────────────

Deno.test("#1 parcelas: serviço de R$ 30 à vista com corpo pedindo R$ 300 em 30/60 → 1 parcela de R$ 30", () => {
  const p = payloadDe(recibo(TRINTA, "30.00"));
  const parc = p.Parcelas as Array<Record<string, unknown>>;
  assertEq([(p.Cabecalho as Record<string, unknown>).nQtdeParc, parc.length, parc[0].nValor, parc[0].nPercentual], [1, 1, 30, 100], "rateio do recibo");
  assertEq((p.ServicosPrestados as unknown[]).length, 1, "serviços do recibo, não do corpo");
});

Deno.test("#1 parcelas: 30/60 congelado no recibo rateia R$ 30,01 em centavos (15,00 + 15,01)", () => {
  const p = payloadDe(recibo([S("501", 1, 30.01)], "30.01", { condicoes: { payment_method: "30_60dd" } }));
  const parc = p.Parcelas as Array<Record<string, unknown>>;
  assertEq(parc.map((x) => x.nValor), [15, 15.01], "saldo na última");
});

Deno.test("#1 parcelas: total incompleto ('a orçar') → SEM valores de parcela (nem os do corpo)", () => {
  const p = payloadDe(recibo([S("501", 1, null)], null));
  assertEq(["Parcelas" in p, (p.Cabecalho as Record<string, unknown>).nQtdeParc], [false, 1], "sem Parcelas");
});

Deno.test("#1 parcelas: forma de pagamento desconhecida no recibo → recusa antes do HTTP", async () => {
  await lancaCom(() => Promise.resolve(payloadDe(recibo(TRINTA, "30.00", { condicoes: { payment_method: "45dd" } }))), "desconhecida", "método");
});

Deno.test("#1 releitura: ERP com parcelas de R$ 150 + 150 para recibo de R$ 30 → pendente, nunca confirmada", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  const incluir = s.deps.incluirOS;
  s.deps.incluirOS = async (p) => {
    const r = await incluir(p);
    const os = s.oss.get(CHAVE)!;
    os.parcelas = [{ nParcela: 1, nValor: 150 }, { nParcela: 2, nValor: 150 }];
    os.nQtdeParc = 2;
    return r;
  };
  const r = await enviar(s, r0);
  // Pendente (linhas nulas), mas o total LIDO vai ao banco (Codex pós-migration #4): o registro local não cai no congelado.
  assertEq(
    [r.veredito_local, r.estado, s.confirmacoes[0].p_valor_observado, s.confirmacoes[0].p_linhas_erp],
    ["pendente", "despachada", "30.00", null],
    "parcela errada não confirma, mas preserva o valor lido",
  );
});

Deno.test("#1 conferência das parcelas: valor, nº 1..n sem repetir e VENCIMENTO do dia do envio (Codex r1 #5)", () => {
  const r0 = recibo([S("501", 1, 30.01)], "30.01", { condicoes: { payment_method: "30_60dd" } });
  // 04/12/2026 (SP) + 30 e + 60 dias.
  const V1 = "03/01/2027", V2 = "02/02/2027";
  const c = (parcelas: unknown[], n?: number) => ({ Cabecalho: { nQtdeParc: n ?? parcelas.length }, Parcelas: parcelas });
  const P = (n: number, v: number, d: string) => ({ nParcela: n, nValor: v, dDtVenc: d });
  assertEq(conferirParcelasOs(r0, c([P(2, 15.01, V2), P(1, 15, V1)]), [AGORA]), null, "fora de ordem confere");
  assertEq(conferirParcelasOs(r0, c([P(1, 15.01, V1), P(2, 15, V2)]), [AGORA]) !== null, true, "valores trocados");
  assertEq(conferirParcelasOs(r0, c([P(1, 30.01, V1)]), [AGORA]) !== null, true, "1 parcela");
  assertEq(conferirParcelasOs(r0, c([P(1, 15.000001, V1), P(2, 15.01, V2)]), [AGORA]) !== null, true, "fração de centavo");
  assertEq(conferirParcelasOs(r0, c([P(1, 15, "04/12/2026"), P(2, 15.01, "04/12/2026")]), [AGORA]) !== null, true, "vencimentos antecipados");
  assertEq(conferirParcelasOs(r0, c([P(1, 15, V1), P(1, 15.01, V2)]), [AGORA]) !== null, true, "nParcela repetido");
  assertEq(conferirParcelasOs(r0, c([P(1, 15, V1), P(2, 15.01, V2)]), [new Date("2026-11-20T15:00:00Z")]) !== null, true, "outro dia de envio");
  assertEq(conferirParcelasOs(r0, { Cabecalho: {} }, [AGORA]) !== null, true, "sem Parcelas é inconclusiva");
});

Deno.test("#2 releitura: 1ª consulta falha (pendente), 2ª comprova '00042' e R$ 30 — sem IncluirOS nem despacho novo", async () => {
  const s = simulador({ total: 30, numero: "00042" });
  const r0 = recibo(TRINTA, "30.00");
  // 1ª: a inclusão volta SEM número e a releitura falha.
  const incluir = s.deps.incluirOS;
  s.deps.incluirOS = async (p) => {
    await incluir(p);
    s.deps.consultaFalha = true;
    const os = s.oss.get(CHAVE)!;
    return { nCodOS: os.nCodOS, cCodIntOS: CHAVE };
  };
  const d1 = await enviar(s, r0);
  assertEq([d1.estado, d1.cNumOS, d1.gravouNoBanco], ["despachada", CHAVE, true], "1ª pendente");
  // 2ª: o recibo agora tem o PID; a consulta volta.
  s.deps.consultaFalha = false;
  const r1 = depois(r0, s.confirmacoes[0], "despachada");
  const http = s.http();
  const d2 = await enviar(s, r1);
  assertEq(
    [s.http(), s.despachos.length, d2.estado, d2.cNumOS, s.confirmacoes[1].p_despacho_id, s.confirmacoes[1].p_desfecho],
    [http, 1, "confirmada", "00042", "d1", "duplicidade"],
    "releitura sem reinclusão nem despacho novo",
  );
});

Deno.test("registro local: a edge manda à RPC a ordem, o recibo, o pedido e o payload — o total é o que o BANCO devolve", async () => {
  const db = bancoLocal(45);
  const r0 = recibo(TRINTA, "30.00", { estado: "confirmada", erp_id: 7001, erp_numero: "00030" });
  const d = { nCodOS: 7001, cNumOS: "00030", estado: "confirmada", veredito_local: null, valor_observado: "30.00", reconciliada: true, primeiro: false, gravouNoBanco: true, payloadEnviado: { p: 1 } };
  const { total } = await registrarLocalOs(db.deps, { orderId: ORDER, recibo: r0, desfecho: d, pedido: { status: "pedido_recebido" } });
  assertEq(
    [total, db.chamadas.length, db.chamadas[0].orderId, db.chamadas[0].reciboId, JSON.stringify(db.chamadas[0].payload)],
    [45, 1, ORDER, r0.id, '{"p":1}'],
    "uma chamada, total do banco (nunca o observado desta edge)",
  );
});

Deno.test("registro local: total ilegível devolvido pela RPC → lança (ausente ≠ zero)", async () => {
  const db = bancoLocal(Number.NaN);
  const r0 = recibo(TRINTA, "30.00", { estado: "confirmada", erp_id: 7001 });
  const d = { nCodOS: 7001, cNumOS: "00030", estado: "confirmada", veredito_local: null, valor_observado: "30.00", reconciliada: true, primeiro: false, gravouNoBanco: true, payloadEnviado: null };
  await lancaCom(() => registrarLocalOs(db.deps, { orderId: ORDER, recibo: r0, desfecho: d, pedido: {} }), "total ilegível", "NaN");
});

// ── Codex r2 #3: divergente TEM registro local ──────────────────────────────────────────────────────────────────

Deno.test("#3 divergente (R$ 0,01 a mais) → registro local pedido com o PID observado", async () => {
  const s = simulador({ total: 30.01 });
  const db = bancoLocal(30.01);
  const r0 = recibo(TRINTA, "30.00");
  const d = await enviar(s, r0);
  const { total } = await registrarLocalOs(db.deps, { orderId: ORDER, recibo: r0, desfecho: d, pedido: { status: "pedido_recebido" } });
  assertEq([d.estado, Number(d.valor_observado), db.chamadas.length, total], ["divergente", 30.01, 1, 30.01], "divergente registrada");
});

Deno.test("#3 divergente terminal com tabelas locais vazias → completa o registro sem despacho nem confirmação", async () => {
  const s = simulador({ total: 30.01 });
  const r0 = recibo(TRINTA, "30.00");
  await enviar(s, r0);
  const r1 = depois(r0, s.confirmacoes[0], "divergente");
  const db = bancoLocal(30.01);
  const http = s.http();
  const d = await enviar(s, r1);
  await registrarLocalOs(db.deps, { orderId: ORDER, recibo: r1, desfecho: d, pedido: {} });
  assertEq([s.http(), s.despachos.length, s.confirmacoes.length, d.estado, db.chamadas.length], [http, 1, 1, "divergente", 1], "recomposta");
});

Deno.test("r1 #3 lápide: pedido excluído → os_excluida ANTES de qualquer despacho ou HTTP", async () => {
  const s = simulador({ total: 30 });
  s.deps.osExcluida = () => Promise.resolve(true);
  const e = await lancaCom(() => enviar(s, recibo(TRINTA, "30.00")), "foi excluída", "lápide");
  assertEq([e instanceof OsAcaoNoOmieError && e.motivo, s.http(), s.despachos.length], ["os_excluida", 0, 0], "nada despachado");
});

// ── Codex r2 #4: OS excluída não ressuscita; PID conhecido nunca reinclui ───────────────────────────────────────

Deno.test("#4 confirmada + OS EXCLUÍDA no Omie → os_excluida, nada recomposto", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  await enviar(s, r0);
  const r1 = depois(r0, s.confirmacoes[0], "confirmada");
  s.oss.delete(CHAVE);   // delete_order bem-sucedido no Omie
  const e = await lancaCom(() => enviar(s, r1), "excluída", "excluída");
  assertEq([e instanceof OsAcaoNoOmieError && e.motivo, s.http(), s.despachos.length], ["os_excluida", 1, 1], "sem reinclusão");
});

Deno.test("#4 despachada com PID + OS excluída → os_excluida, NUNCA IncluirOS de novo", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  const incluir = s.deps.incluirOS;
  s.deps.incluirOS = async (p) => {
    const r = await incluir(p);
    s.deps.consultaFalha = true;
    return r;
  };
  await enviar(s, r0);
  s.deps.consultaFalha = false;
  s.oss.delete(CHAVE);
  const r1 = depois(r0, s.confirmacoes[0], "despachada");
  const e = await lancaCom(() => enviar(s, r1), "excluída", "excluída");
  assertEq([e instanceof OsAcaoNoOmieError && e.motivo, s.http(), s.despachos.length], ["os_excluida", 1, 1], "nada reincluído");
});

Deno.test("#4 PID do recibo ≠ PID que a chave devolve, ou consulta que falha → lança sem recompor", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  await enviar(s, r0);
  const r1 = depois(r0, s.confirmacoes[0], "confirmada");
  const porPid = s.deps.consultarOSPorPid;
  s.deps.consultarOSPorPid = async (pid) => {
    const c = (await porPid(pid)) as { Cabecalho: Record<string, unknown> };
    return { ...c, Cabecalho: { ...c.Cabecalho, nCodOS: 9999 } };
  };
  await lancaCom(() => enviar(s, r1), "outra OS", "outro PID");
  s.deps.consultarOSPorPid = porPid;
  s.deps.consultaFalha = true;
  await lancaCom(() => enviar(s, depois(r0, s.confirmacoes[0], "confirmada"), payloadDe(r0)), "Não deu para conferir", "consulta falhou");
});

Deno.test("#4 confirmada + OS CANCELADA → os_cancelada", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  await enviar(s, r0);
  s.oss.get(CHAVE)!.cancelada = "S";
  const e = await lancaCom(() => enviar(s, depois(r0, s.confirmacoes[0], "confirmada"), payloadDe(r0)), "CANCELADA", "cancelada");
  assertEq(e instanceof OsAcaoNoOmieError && e.motivo, "os_cancelada", "motivo");
});

// ── Codex r2 #8: preço desconhecido ≠ gratuidade ────────────────────────────────────────────────────────────────

Deno.test("#8 itens: ausente só casa com 'a orçar' (null); 0 só com 0", () => {
  const it = (u?: number) => [{ omie_codigo_servico: 501, category: "Serra", quantity: 1, ...(u === undefined ? {} : { unitPrice: u }) }];
  assertEq(itensOsConferemComRecibo(it(), [S("501", 1, 0)]), false, "ausente × 0");
  assertEq(itensOsConferemComRecibo(it(0), [S("501", 1, null)]), false, "0 × a orçar");
  assertEq(itensOsConferemComRecibo(it(0), [S("501", 1, 0)]), true, "0 × 0");
  assertEq(itensOsConferemComRecibo(it(), [S("501", 1, null)]), true, "ausente × a orçar");
  assertEq(itensOsConferemComRecibo(it(30), [S("501", 1, 30)]), true, "30 × 30");
});

Deno.test("itens da OS × recibo: código, avulso por descrição, multiconjunto", () => {
  const L = [S("501", 2, 10.121), S(null, 1, null, "Faca especial")];
  const it = [{ omie_codigo_servico: 501, category: "Serra", quantity: 2, unitPrice: 10.121 }, { category: "Faca especial", quantity: 1 }];
  assertEq(itensOsConferemComRecibo(it, L), true, "confere");
  assertEq(itensOsConferemComRecibo([it[0], { ...it[1], category: "Faca comum" }], L), false, "descrição ≠");
  assertEq(itensOsConferemComRecibo([{ ...it[0], quantity: 3 }, it[1]], L), false, "quantidade ≠");
  assertEq(itensOsConferemComRecibo([it[0], it[0]], [L[0], L[0]]), true, "[A,A] = [A,A]");
  assertEq(itensOsConferemComRecibo([it[0], it[1]], [L[0], L[0]]), false, "[A,B] ≠ [A,A]");
});

// ── Codex r2 P1: desconto de linha ──────────────────────────────────────────────────────────────────────────────

Deno.test("P1 desconto: serviço de R$ 30 com R$ 1 de desconto no recibo passa (o desconto é do recibo) e confirma 29", async () => {
  const L = [S("501", 1, 30, null, 1)];
  assertEq(itensOsConferemComRecibo([{ omie_codigo_servico: 501, category: "Serra", quantity: 1, unitPrice: 30 }], L), true, "comparador");
  const s = simulador({ total: 29 });
  const r0 = recibo(L, "29.00");
  const r = await enviar(s, r0);
  assertEq([r.veredito_local, (payloadDe(r0).Parcelas as Array<Record<string, unknown>>)[0].nValor], ["confirmada", 29], "confirma o líquido");
});

// ── Codex r2 #9: vendedor e TITULAR conferidos antes de qualquer efeito ────────────────────────────────────────

const CTX = {
  userId: "vend-1", titularUserId: "tit-A", orderId: ORDER, clienteDeclarado: undefined,
  itens: [{ omie_codigo_servico: 501, category: "Serra", quantity: 1, unitPrice: 30 }], metodoPagamento: undefined,
};

Deno.test("#9 validação: vendedor, titular, cliente declarado, conta/OS, itens e pagamento", () => {
  const r0 = recibo(TRINTA, "30.00");
  assertEq(validarReciboOs(r0, CTX), null, "passa");
  assertEq(validarReciboOs(r0, { ...CTX, userId: null })?.includes("vendedor autenticado"), true, "sem vendedor");
  assertEq(validarReciboOs(r0, { ...CTX, userId: "vend-2" })?.includes("outro vendedor"), true, "outro vendedor");
  assertEq(validarReciboOs(r0, { ...CTX, titularUserId: "tit-B" })?.includes("titular"), true, "titular atual B ≠ congelado A");
  assertEq(validarReciboOs(r0, { ...CTX, clienteDeclarado: 999 })?.includes("cliente da OS"), true, "cliente declarado ≠");
  assertEq(validarReciboOs(r0, { ...CTX, orderId: "00000000-0000-0000-0000-000000000002" })?.includes("outra OS"), true, "outra OS");
  assertEq(validarReciboOs(r0, { ...CTX, metodoPagamento: "30_60dd" })?.includes("forma de pagamento"), true, "pagamento ≠");
  assertEq(validarReciboOs(r0, { ...CTX, itens: [{ ...CTX.itens[0], unitPrice: 300 }] })?.includes("serviços"), true, "itens ≠");
  assertEq(validarReciboOs({ ...r0, estado: "sem_efeito" }, CTX)?.includes("não despacha"), true, "sem_efeito");
  assertEq(validarReciboOs({ ...r0, estado: "divergente", erp_id: 7001 }, CTX), null, "terminal com PID passa (só completa)");
});

Deno.test("r1 #3 + A3/B1 index.ts: delete_order grava a lápide COM A PROVA, depois da exclusão provada e antes dos deletes", async () => {
  const src = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  const ini = src.indexOf('case "delete_order": {');
  const recibos = src.indexOf('.select("id, chave_externa, cliente_conta, erp_id, pedido_recibo_despacho(count)")', ini);
  const prova = src.indexOf("const naoPode = await excluirOsDoRecibo(depsExclusao, recibosDoPedido, pidEspelho, pidReserva, ausentes);", ini);
  const lapide = src.indexOf('rpc("registrar_exclusao_os", {', ini);
  const comProva = src.indexOf("p_prova: provaDaExclusaoOs(recibosDoPedido, ausentes),", ini);
  const locais = src.indexOf("const falhaLocal = await apagarRegistroLocal(", ini);
  assertEq([ini > 0, recibos > ini, prova > recibos, lapide > prova, comProva > lapide, locais > comProva], [true, true, true, true, true, true],
    "recibos lidos → Omie provado → lápide com a prova → deletes locais");
  assertEq(src.slice(ini, src.indexOf('case "check_os_exists": {')).includes('rpc("registrar_exclusao_os", { p_order_id: deleteOrderId })'), false,
    "nenhuma lápide sem prova sobrou no delete_order");
});

Deno.test("A3/B2+B5 index.ts: o legado PROVA a ausência antes da lápide e apaga em ordem; sync_deleted_orders idem, sem Promise.all", async () => {
  const src = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  const ini = src.indexOf('case "delete_order": {');
  const fim = src.indexOf('case "check_os_exists": {');
  const omie = src.indexOf("const legado = await excluirOsLegada(depsExclusao, pidEspelho, pidReserva);", ini);
  const lapide = src.indexOf('rpc("registrar_exclusao_os_legado", {', ini);
  const comProva = src.indexOf("p_prova: { ausentes: legado.ausentes },", ini);
  const apagar = src.indexOf("const falhaLocal = await apagarRegistroLocal(", ini);
  assertEq([omie > ini, lapide > omie, comProva > lapide, apagar > comProva, apagar < fim], [true, true, true, true, true], "delete_order legado");
  const trecho = src.slice(ini, fim);
  assertEq([trecho.includes('"ExcluirOS", {\n'), trecho.includes("Continue with local delete even if Omie fails"),
    (trecho.match(/\.delete\(\)/g) ?? []).length], [false, false, 1], "sem ExcluirOS tolerado nem delete solto fora do apagarRegistroLocal");
  const sync = src.indexOf('case "sync_deleted_orders": {');
  const fimSync = src.indexOf("default:", sync);
  const lapideSync = src.indexOf('rpc("registrar_exclusao_os_legado", {', sync);
  const provaSync = src.indexOf("p_prova: { ausentes: [Number(os.omie_codigo_os)] },", sync);
  const apagaSync = src.indexOf("const falha = await apagarRegistroLocal(", sync);
  assertEq([sync > 0, lapideSync > sync, provaSync > lapideSync, apagaSync > provaSync, apagaSync < fimSync], [true, true, true, true, true], "sync_deleted_orders");
  const corpoSync = src.slice(sync, fimSync);
  assertEq([corpoSync.includes("deleteOrphanOs"), (corpoSync.match(/\.delete\(\)/g) ?? []).length, corpoSync.includes("falhasLocais++")],
    [false, 1, true], "sync: um só delete (o do apagarRegistroLocal) e a falha local conta");
});

Deno.test("#9 index.ts: o desvio do recibo vem ANTES do syncClienteOmie e do conferirVinculoOS legado", async () => {
  const src = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  const inicio = src.indexOf('case "sync_order": {');
  const desvio = src.indexOf("await syncOrderPorRecibo(", inicio);
  const sync = src.indexOf("clienteResult = await syncClienteOmie(", inicio);
  const vinc = src.indexOf("await conferirVinculoOS(supabaseAdmin, orderUserId", inicio);
  assertEq([inicio > 0, desvio > inicio, desvio < sync, desvio < vinc], [true, true, true, true], "ordem");
  // E o caminho do recibo nunca chama o syncClienteOmie (que grava vínculo pelo register_carteira_member).
  const corpo = src.slice(src.indexOf("async function syncOrderPorRecibo("), src.indexOf("// Função para alterar Ordem de Serviço no Omie"));
  assertEq([corpo.length > 0, corpo.includes("syncClienteOmie("), corpo.includes("register_carteira_member")], [true, false, false], "sem syncCliente");
});

// ── Codex r1 (rodada do PR-A2) ──────────────────────────────────────────────────────────────────────────────────

Deno.test("r1 #4: outra aba vinculou o PID entre a leitura e o despacho → sem IncluirOS; excluída → os_excluida", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  const incluir = s.deps.incluirOS;
  s.deps.incluirOS = async (p) => {
    const r = await incluir(p);
    s.deps.consultaFalha = true;
    return r;
  };
  await enviar(s, r0);                       // aba B: OS criada, leitura falhou → pendente com PID
  s.deps.consultaFalha = false;
  s.deps.incluirOS = incluir;
  const http = s.http();
  const d = await enviar(s, r0);             // aba A: ainda leu erp_id null
  assertEq([s.http(), d.estado, s.confirmacoes[1].p_desfecho], [http, "confirmada", "duplicidade"], "releitura, não reinclusão");
  s.oss.delete(CHAVE);                       // e se a OS foi excluída nesse meio-tempo:
  const e = await lancaCom(() => enviar(s, r0), "excluída", "excluída");
  assertEq([e instanceof OsAcaoNoOmieError && e.motivo, s.http()], ["os_excluida", http], "nenhum IncluirOS");
});

Deno.test("r3 P1 vencimento: OS legada confirmada ONTEM e adotada hoje → parcelas contam do dia da RESERVA (confirma)", async () => {
  const ONTEM = new Date(AGORA.getTime() - 86_400_000);
  const AMANHA = new Date(AGORA.getTime() + 86_400_000);
  const rodar = async (confirmacaoReserva: Date | null, diaDaOs: Date = ONTEM) => {
    const s = simulador({ total: 30 });
    const r0 = recibo([S("501", 1, 30)], "30.00", { condicoes: { payment_method: "30_60dd" } });
    const pOntem = aplicarReciboNoPayload(
      { Cabecalho: { cCodIntOS: CHAVE, nCodCli: 555, cEtapa: "10", nQtdeParc: 2 }, ServicosPrestados: [], Parcelas: [] }, r0, diaDaOs);
    s.oss.set(CHAVE, {
      nCodOS: 6501, cNumOS: "00651", nCodCli: 555, servicos: pOntem.ServicosPrestados as unknown[], total: 30, cancelada: "N",
      parcelas: pOntem.Parcelas as unknown[], nQtdeParc: (pOntem.Cabecalho as Record<string, unknown>).nQtdeParc, chave: CHAVE,
    });
    s.estado.pidReserva = 6501;
    s.estado.confirmacaoReserva = confirmacaoReserva;
    return (await enviar(s, r0)).estado;
  };
  // Controles: sem confirmação da reserva, o vencimento de ontem não casa; e uma confirmação DEPOIS do despacho (a do
  // próprio recibo — Codex r4 #8) não legitima parcelas contadas desse dia posterior.
  assertEq(
    [await rodar(ONTEM), await rodar(null), await rodar(AMANHA, AMANHA)],
    ["confirmada", "despachada", "despachada"], "só a confirmação legada ANTERIOR ao despacho conta");
});

Deno.test("r1 #4: reserva legada JÁ vinculada a um PID → sem IncluirOS, confirma por releitura desse PID", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  const p = payloadDe(r0);
  s.oss.set(CHAVE, {
    nCodOS: 6500, cNumOS: "00650", nCodCli: 555, servicos: p.ServicosPrestados as unknown[], total: 30, cancelada: "N",
    parcelas: p.Parcelas as unknown[], nQtdeParc: 1, chave: CHAVE,
  });
  s.estado.pidReserva = 6500;
  const d = await enviar(s, r0);
  assertEq([s.http(), d.nCodOS, d.estado, d.cNumOS], [0, 6500, "confirmada", "00650"], "PID da reserva");
});

Deno.test("pós-migration r2 #3: releitura SEM total de recibo pendente já observado → não confirma, mantém o valor", async () => {
  const s = simulador({ total: 80 });
  const r0 = { ...recibo(TRINTA, "30.00", { estado: "despachada", erp_id: 6600 }), valor_observado: "80.00" } as ReciboEnvio;
  const p = payloadDe(r0);
  s.oss.set(CHAVE, {
    nCodOS: 6600, cNumOS: "00660", nCodCli: 555, servicos: p.ServicosPrestados as unknown[], total: undefined as unknown as number,
    cancelada: "N", parcelas: p.Parcelas as unknown[], nQtdeParc: 1, chave: CHAVE,
  });
  await s.deps.registrarDespacho(r0.id);
  const d = await enviar(s, r0);
  assertEq([s.confirmacoes.length, d.estado, d.valor_observado, d.gravouNoBanco], [0, "despachada", "80.00", false], "sem confirmação, valor preservado");
});

Deno.test("pós-migration r2 P1: PID ADOTADO da reserva já excluído → os_excluida e o despacho FECHA (nada em voo)", async () => {
  const s = simulador({ total: 30 });
  s.estado.pidReserva = 7777;   // não existe no ERP simulado: ausência afirmada
  const e = await lancaCom(() => enviar(s, recibo(TRINTA, "30.00")), "não existe mais", "excluída");
  assertEq([e instanceof OsAcaoNoOmieError && e.motivo, s.despachos.length, s.despachos[0].desfecho], ["os_excluida", 1, "erro_transporte"], "despacho fechado");
});

Deno.test("r1 #8: OS CANCELADA logo após a inclusão → vincula o PID (pendente) e devolve os_cancelada, nunca sucesso", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  const incluir = s.deps.incluirOS;
  s.deps.incluirOS = async (p) => {
    const r = await incluir(p);
    s.oss.get(CHAVE)!.cancelada = "S";
    return r;
  };
  const e = await lancaCom(() => enviar(s, r0), "CANCELADA", "cancelada");
  assertEq([e instanceof OsAcaoNoOmieError && e.motivo, s.confirmacoes[0].p_valor_observado], ["os_cancelada", null], "pendente com PID");
});

Deno.test("r1 #8: PID conhecido + a CHAVE devolve OUTRA OS cancelada → consulta pelo PID decide (a nossa segue ativa)", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  await enviar(s, r0);
  const r1 = depois(r0, s.confirmacoes[0], "confirmada");
  s.deps.consultarOS = () => Promise.resolve({ Cabecalho: { nCodOS: 9999, cCodIntOS: CHAVE, nCodCli: 555 }, InfoCadastro: { cCancelada: "S" } });
  const d = await enviar(s, r1);
  assertEq([d.estado, d.nCodOS], ["confirmada", r1.erp_id], "a nossa, pelo PID");
});

Deno.test("r1 #6: terminal com o carrinho JÁ mudado passa a validação e recompõe com os itens do recibo", () => {
  const r0 = recibo([S("501", 1, 30)], "30.00", { estado: "divergente", erp_id: 7001 });
  assertEq(validarReciboOs(r0, { ...CTX, itens: [{ ...CTX.itens[0], quantity: 2 }], metodoPagamento: "30_60dd" }), null, "terminal não confere o corpo");
  const it = itensDoRecibo([{ ...S("501", 1, 30), x: { category: "Serra circular", brandModel: "X1" } }, S(null, 2, null, "Faca especial")]);
  assertEq(it, [
    { category: "Serra circular", quantity: 1, omie_codigo_servico: 501, unitPrice: 30, brandModel: "X1" },
    { category: "Faca especial", quantity: 2 },
  ], "itens congelados");
});

function erpExclusao(oss: Array<{ pid: number; chave: string; cliente: number }>, opts: { excluirNaoApaga?: boolean } = {}) {
  const vivas = new Map(oss.map((o) => [o.pid, o]));
  const excluidas: number[] = [];
  const resp = (o: { pid: number; chave: string; cliente: number }) => ({
    Cabecalho: { nCodOS: o.pid, cNumOS: String(o.pid), cCodIntOS: o.chave, nCodCli: o.cliente }, InfoCadastro: { cCancelada: "N" },
  });
  return {
    excluidas,
    deps: {
      consultarOS: (chave: string) => {
        const o = [...vivas.values()].find((x) => x.chave === chave);
        return o ? Promise.resolve(resp(o)) : AUSENTE();
      },
      consultarOSPorPid: (pid: number) => {
        const o = vivas.get(pid);
        return o ? Promise.resolve(resp(o)) : AUSENTE();
      },
      excluirOS: (pid: number) => {
        excluidas.push(pid);
        if (!opts.excluirNaoApaga) vivas.delete(pid);
        return Promise.resolve({});
      },
      osAusente: (e: unknown) => /n[aã]o cadastrad/i.test(e instanceof Error ? e.message : String(e)),
    },
  };
}
const RX = (erp_id: number | null, despachos = 1) => ({ chave_externa: CHAVE, cliente_conta: 555, erp_id, despachos });

Deno.test("pós-migration #1 exclusão: reserva legada ADOTADA (recibo sem PID, 0 despachos) → confere pelo PID e exclui", async () => {
  const e = erpExclusao([{ pid: 9001, chave: CHAVE, cliente: 555 }]);
  assertEq([await excluirOsDoRecibo(e.deps, [RX(null, 0)], null, 9001), e.excluidas], [null, [9001]], "OS viva da reserva excluída e provada");
  const outra = erpExclusao([{ pid: 9001, chave: "OS_outra", cliente: 999 }]);
  const m = await excluirOsDoRecibo(outra.deps, [RX(null, 0)], 9001, null);
  assertEq([typeof m === "string" && m.includes("não é a da chave"), outra.excluidas], [true, []], "PID local de outra chave: nada excluído");
  const div = erpExclusao([{ pid: 9001, chave: CHAVE, cliente: 555 }]);
  const m2 = await excluirOsDoRecibo(div.deps, [RX(null, 0)], 9001, 9002);
  assertEq([typeof m2 === "string" && m2.includes("o espelho aponta para a OS 9001 e a reserva para a OS 9002"), div.excluidas], [true, []], "espelho ≠ reserva");
  // A reserva decide: aponta para uma OS de OUTRA chave enquanto a chave do recibo devolve outra OS — nada excluído
  // (sem ler a reserva, a consulta pela chave excluiria a 9002 e o pedido sairia com a 9001 viva).
  const cruzada = erpExclusao([{ pid: 9001, chave: "OS_outra", cliente: 999 }, { pid: 9002, chave: CHAVE, cliente: 555 }]);
  const m3 = await excluirOsDoRecibo(cruzada.deps, [RX(null, 0)], null, 9001);
  assertEq([typeof m3 === "string", cruzada.excluidas], [true, []], "reserva de outra chave: nada excluído");
});

Deno.test("pós-migration #3: a confirmação leva a versão do recibo RELIDO depois do despacho (leitura velha não ganha)", async () => {
  const s = simulador({ total: 30 });
  const r0 = { ...recibo(TRINTA, "30.00"), versao: 4 };
  s.estado.relido = { ...r0, versao: 5 };
  await enviar(s, r0);
  assertEq(s.confirmacoes[0].p_versao_esperada, 5, "versão do recibo relido");
});

Deno.test("r1 #1 exclusão: PID do espelho ≠ PID do recibo → nada excluído (o espelho pode ser de outro cliente)", async () => {
  const e = erpExclusao([{ pid: 7001, chave: CHAVE, cliente: 555 }, { pid: 7002, chave: "OS_outra", cliente: 999 }]);
  const m = await excluirOsDoRecibo(e.deps, [RX(7001)], 7002);
  assertEq([m !== null, e.excluidas], [true, []], "conflito barra antes de excluir");
});

Deno.test("r1 #2 exclusão: ExcluirOS devolve {} e a OS SEGUE no Omie → não apaga o local", async () => {
  const e = erpExclusao([{ pid: 7001, chave: CHAVE, cliente: 555 }], { excluirNaoApaga: true });
  const m = await excluirOsDoRecibo(e.deps, [RX(7001)], 7001);
  assertEq([m?.includes("segue no Omie"), e.excluidas], [true, [7001]], "sem prova");
});

Deno.test("r1 #2 exclusão: recibo despachado SEM PID com a OS criada → acha pela chave, exclui e prova", async () => {
  const e = erpExclusao([{ pid: 7001, chave: CHAVE, cliente: 555 }]);
  const m = await excluirOsDoRecibo(e.deps, [RX(null)], null);
  assertEq([m, e.excluidas], [null, [7001]], "excluída pela chave");
});

Deno.test("r1 exclusão: sem documento (ausência provada pela chave) e PID conhecido já excluído → pode apagar", async () => {
  const vazio = erpExclusao([]);
  assertEq(await excluirOsDoRecibo(vazio.deps, [RX(null)], null), null, "chave ausente");
  assertEq(await excluirOsDoRecibo(vazio.deps, [RX(7001)], 7001), null, "PID já ausente");
  const semDespacho = erpExclusao([{ pid: 7001, chave: CHAVE, cliente: 555 }]);
  // Recibo sem despacho e nenhum PID local: a CHAVE adotada ainda decide (IncluirOS legado aceito sem PID gravado —
  // Codex pós-migration r2 #1): a OS viva é excluída e provada antes de apagar.
  assertEq([await excluirOsDoRecibo(semDespacho.deps, [RX(null, 0)], null), semDespacho.excluidas], [null, [7001]], "OS legada sem PID gravado: excluída pela chave");
});

// ── A3: a prova da exclusão ──────────────────────────────────────────────────────────────────────────────────────
Deno.test("A3/B1 exclusão: os PIDs provados ausentes vão para a prova — pelo PID, pela chave e o PID local já ausente", async () => {
  const peloPid = erpExclusao([{ pid: 7001, chave: CHAVE, cliente: 555 }]);
  const a1: number[] = [];
  assertEq([await excluirOsDoRecibo(peloPid.deps, [RX(7001)], 7001, 7001, a1), a1], [null, [7001]], "PID do recibo excluído e provado");
  const pelaChave = erpExclusao([{ pid: 7002, chave: CHAVE, cliente: 555 }]);
  const a2: number[] = [];
  assertEq([await excluirOsDoRecibo(pelaChave.deps, [RX(null)], null, null, a2), a2], [null, [7002]], "achado pela chave, excluído e provado");
  const vazio = erpExclusao([]);
  const a3: number[] = [];
  assertEq([await excluirOsDoRecibo(vazio.deps, [RX(null, 0)], null, 9001, a3), a3], [null, [9001]], "PID local que o recibo não conhece, já ausente");
  const a4: number[] = [];
  assertEq([await excluirOsDoRecibo(vazio.deps, [RX(null)], null, null, a4), a4], [null, []], "chave ausente: nenhum PID provado (a prova leva os despachos)");
  const viva = erpExclusao([{ pid: 7003, chave: CHAVE, cliente: 555 }], { excluirNaoApaga: true });
  const a5: number[] = [];
  const m = await excluirOsDoRecibo(viva.deps, [RX(7003)], 7003, null, a5);
  assertEq([m?.includes("segue no Omie"), a5], [true, []], "OS que segue viva NUNCA entra em ausentes");
});

Deno.test("A3/B1 provaDaExclusaoOs: recibos com o nº de despachos lido e ausentes sem repetição", () => {
  assertEq(provaDaExclusaoOs([{ id: "r1", despachos: 2 }, { id: "r2", despachos: 0 }], [7001, 7001]),
    { recibos: [{ id: "r1", despachos: 2 }, { id: "r2", despachos: 0 }], ausentes: [7001] }, "forma da prova");
});

Deno.test("A3/B2 excluirOsLegada: espelho E reserva, só a ausência AFIRMADA pela consulta conta", async () => {
  const ok = erpExclusao([{ pid: 8801, chave: "leg", cliente: 1 }, { pid: 8802, chave: "leg2", cliente: 1 }]);
  assertEq([await excluirOsLegada(ok.deps, 8801, 8802), ok.excluidas], [{ ausentes: [8801, 8802], motivo: null }, [8801, 8802]], "os dois PIDs locais excluídos e provados");
  const mesmo = erpExclusao([{ pid: 8801, chave: "leg", cliente: 1 }]);
  assertEq([await excluirOsLegada(mesmo.deps, 8801, 8801), mesmo.excluidas], [{ ausentes: [8801], motivo: null }, [8801]], "espelho = reserva: um ExcluirOS só");
  const soReserva = erpExclusao([{ pid: 8802, chave: "leg2", cliente: 1 }]);
  assertEq((await excluirOsLegada(soReserva.deps, null, 8802)).ausentes, [8802], "PID só na reserva (sem espelho) também sai");
  const viva = erpExclusao([{ pid: 8801, chave: "leg", cliente: 1 }], { excluirNaoApaga: true });
  const r = await excluirOsLegada(viva.deps, 8801, null);
  assertEq([r.ausentes, r.motivo?.includes("a OS 8801 segue no Omie")], [[], true], "ExcluirOS que não apaga: sem prova, com motivo");
  const recusa = erpExclusao([{ pid: 8801, chave: "leg", cliente: 1 }]);
  recusa.deps.excluirOS = () => Promise.reject(new Error("OS faturada não pode ser excluída"));
  const rf = await excluirOsLegada(recusa.deps, 8801, null);
  assertEq([rf.ausentes, rf.motivo?.includes("faturada")], [[], true], "Omie recusa o ExcluirOS (tolerado pelo legado): a consulta mostra viva");
  const cega = erpExclusao([]);
  cega.deps.consultarOSPorPid = () => Promise.reject(new Error("timeout"));
  const rc = await excluirOsLegada(cega.deps, 8801, null);
  assertEq([rc.ausentes, rc.motivo?.includes("não deu para comprovar")], [[], true], "consulta que falha ≠ ausência");
  assertEq(await excluirOsLegada(cega.deps, null, null), { ausentes: [], motivo: null }, "sem PID local: nada a provar");
});

Deno.test("A3/B5 apagarRegistroLocal: ordem fixa com orders POR ÚLTIMO e para no 1º erro (nem orders some)", async () => {
  const feitas: string[] = [];
  const ok = await apagarRegistroLocal((t, c, id) => {
    feitas.push(`${t}.${c}=${id}`);
    return Promise.resolve({ error: null });
  }, "P1");
  assertEq([ok, feitas], [null, ["omie_ordens_servico.order_id=P1", "order_messages.order_id=P1", "order_reviews.order_id=P1",
    "loyalty_points.order_id=P1", "sending_quality_logs.order_id=P1", "orders.id=P1"]], "as 6, em ordem");
  const parciais: string[] = [];
  const m = await apagarRegistroLocal((t) => {
    parciais.push(t);
    return Promise.resolve({ error: t === "order_reviews" ? { message: "RLS" } : null });
  }, "P2");
  assertEq([m, parciais], ["order_reviews: RLS", ["omie_ordens_servico", "order_messages", "order_reviews"]], "erro para ali");
  const lancou = await apagarRegistroLocal((t) => (t === "orders" ? Promise.reject(new Error("OS_RECIBO_SEM_LAPIDE: x")) : Promise.resolve({ error: null })), "P3");
  assertEq(lancou, "orders: OS_RECIBO_SEM_LAPIDE: x", "exceção vira motivo, nunca sucesso");
});
