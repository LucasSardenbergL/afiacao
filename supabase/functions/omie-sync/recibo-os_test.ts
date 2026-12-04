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
  ausenciaAfirmadaDaOS,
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

Deno.test("r1 #3 + A3/B1 index.ts: delete_order grava a lápide COM A PROVA (versão e chaves), depois da exclusão provada e antes de apagar", async () => {
  const src = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  const ini = src.indexOf('case "delete_order": {');
  const recibos = src.indexOf('.select("id, chave_externa, cliente_conta, erp_id, versao, pedido_recibo_despacho(count)")', ini);
  const prova = src.indexOf("const naoPode = await excluirOsDoRecibo(depsExclusao, recibosDoPedido, pidEspelho, pidReserva, ausentes, chaves, chaveReserva);", ini);
  const lapide = src.indexOf('rpc("registrar_exclusao_os", {', ini);
  const comProva = src.indexOf("p_prova: provaDaExclusaoOs(recibosDoPedido, ausentes, chaves),", ini);
  const locais = src.indexOf('rpc("apagar_registro_local_os", { p_order_id: deleteOrderId })', ini);
  assertEq([ini > 0, recibos > ini, prova > recibos, lapide > prova, comProva > lapide, locais > comProva], [true, true, true, true, true, true],
    "recibos lidos (com versão) → Omie provado → lápide com a prova → apagar atômico");
  const trecho = src.slice(ini, src.indexOf('case "check_os_exists": {'));
  assertEq([trecho.includes('rpc("registrar_exclusao_os", { p_order_id: deleteOrderId })'), trecho.includes("versao: Number(r.versao),"),
    trecho.includes('.select("omie_codigo_os, chave_integracao, omie_codigo_cliente")')], [false, true, true],
    "nenhuma lápide sem prova; a versão e a chave da reserva são lidas");
});

Deno.test("A3/B2+B5 index.ts: legado em 2 fases (iniciar ANTES do Omie), prova com chaves, apagar atômico; sync idem com a ausência afirmada", async () => {
  const src = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  const ini = src.indexOf('case "delete_order": {');
  const fim = src.indexOf('case "check_os_exists": {');
  const fase1 = src.indexOf('rpc("iniciar_exclusao_os_legado", { p_order_id: deleteOrderId })', ini);
  const omie = src.indexOf("const legado = await excluirOsLegada(depsExclusao, pidEspelho, pidReserva, chaveReserva, pidLocal(reservaRec?.omie_codigo_cliente));", ini);
  const lapide = src.indexOf('rpc("registrar_exclusao_os_legado", {', ini);
  const comProva = src.indexOf("p_prova: { ausentes: legado.ausentes, chaves: legado.chaves, tentativa: ini.tentativa ?? null },", ini);
  const naoGravou = src.indexOf('if (r.gravada !== true && r.motivo !== "desligado") {', ini);
  const apagar = src.indexOf('rpc("apagar_registro_local_os", { p_order_id: deleteOrderId })', ini);
  assertEq([fase1 > ini, omie > fase1, lapide > omie, comProva > lapide, naoGravou > comProva, apagar > naoGravou, apagar < fim],
    [true, true, true, true, true, true, true], "iniciar → Omie → lápide com a prova e a tentativa → a FASE 2 decide → apagar");
  const chk = src.slice(fim, src.indexOf('case "sync_deleted_orders": {'));
  assertEq([chk.includes("if (ausenciaAfirmadaDaOS(osAusenteNoOmie, erro)) {"), chk.includes("if (osAusenteNoOmie(erro)) {")], [true, false],
    "r2 P0 #7: check_os_exists (que dispara o delete_order na tela) exige a ausência afirmada");
  const trecho = src.slice(ini, fim);
  assertEq([trecho.includes('"ExcluirOS", {\n'), trecho.includes("Continue with local delete even if Omie fails"),
    (trecho.match(/\.delete\(\)/g) ?? []).length, trecho.includes("apagarRegistroLocal")], [false, false, 0, false],
    "sem ExcluirOS tolerado nem delete solto: o local sai só pela RPC atômica");
  const sync = src.indexOf('case "sync_deleted_orders": {');
  const fimSync = src.indexOf("default:", sync);
  const corpoSync = src.slice(sync, fimSync);
  const ordem = ["if (allOsErr) {", "if (!ausenciaAfirmadaDaOS(osAusenteNoOmie, erro)) {", 'rpc("registrar_exclusao_os_legado", {',
    "p_prova: { ausentes: [Number(os.omie_codigo_os)], chaves: [] },", 'if (r.gravada !== true && r.motivo !== "desligado") {',
    'rpc("apagar_registro_local_os", { p_order_id: os.order_id })'].map((t) => corpoSync.indexOf(t));
  assertEq([ordem.every((x, k) => x > 0 && (k === 0 || x > ordem[k - 1])), (corpoSync.match(/\.delete\(\)/g) ?? []).length, corpoSync.includes("falhasLocais++")],
    [true, 0, true], "sync: leitura conferida → ausência afirmada → lápide → gravada=false mantém → apagar atômico");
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
  const c2: string[] = [];
  assertEq([await excluirOsDoRecibo(pelaChave.deps, [RX(null)], null, null, a2, c2), a2, c2], [null, [7002], [CHAVE]], "achado pela chave, excluído e provado; chave coberta");
  const vazio = erpExclusao([]);
  const a3: number[] = [];
  assertEq([await excluirOsDoRecibo(vazio.deps, [RX(null, 0)], null, 9001, a3), a3], [null, [9001]], "PID local que o recibo não conhece, já ausente");
  const a4: number[] = [];
  const c4: string[] = [];
  assertEq([await excluirOsDoRecibo(vazio.deps, [RX(null)], null, null, a4, c4), a4, c4], [null, [], [CHAVE]], "chave ausente: nenhum PID, a chave provada");
  const viva = erpExclusao([{ pid: 7003, chave: CHAVE, cliente: 555 }], { excluirNaoApaga: true });
  const a5: number[] = [];
  const m = await excluirOsDoRecibo(viva.deps, [RX(7003)], 7003, null, a5);
  assertEq([m?.includes("segue no Omie"), a5], [true, []], "OS que segue viva NUNCA entra em ausentes");
});

Deno.test("A3 r1 P0 #2 exclusão: reserva SEM PID com chave própria → consultada; OS achada entra na exclusão; falha = nada", async () => {
  const vazio = erpExclusao([]);
  const a: number[] = [];
  const c: string[] = [];
  assertEq([await excluirOsDoRecibo(vazio.deps, [RX(7001)], 7001, null, a, c, "leg-x"), c], [null, ["leg-x"]], "chave da reserva ausente: provada");
  const legada = erpExclusao([{ pid: 7005, chave: "leg-x", cliente: 555 }]);
  const a2: number[] = [];
  const c2: string[] = [];
  assertEq([await excluirOsDoRecibo(legada.deps, [RX(null, 0)], null, null, a2, c2, "leg-x"), legada.excluidas, a2, c2.includes("leg-x")],
    [null, [7005], [7005], true], "OS criada pela chave da reserva (PID nunca voltou): excluída e provada");
  const cega = erpExclusao([]);
  cega.deps.consultarOS = (ch: string) => (ch === "leg-x" ? Promise.reject(new Error("timeout")) : AUSENTE());
  const c3: string[] = [];
  const m = await excluirOsDoRecibo(cega.deps, [RX(null)], null, null, [], c3, "leg-x");
  assertEq([m?.includes("leg-x"), c3.includes("leg-x")], [true, false], "consulta da chave que falha: motivo, chave fora da prova");
  const mesma = erpExclusao([]);
  let consultas = 0;
  mesma.deps.consultarOS = () => { consultas++; return AUSENTE(); };
  await excluirOsDoRecibo(mesma.deps, [RX(null)], null, null, [], [], CHAVE);
  assertEq(consultas, 1, "chave da reserva = chave do recibo: uma consulta só");
});

Deno.test("A3 r1 P0 #3 ausenciaAfirmadaDaOS: o predicado E a mensagem falando da OS (\"não cadastrado\" de outra coisa não prova)", () => {
  const pred = (e: unknown) => /n[aã]o cadastrad/i.test(e instanceof Error ? e.message : String(e));
  assertEq([ausenciaAfirmadaDaOS(pred, new Error("Ordem de Serviço não cadastrada")), ausenciaAfirmadaDaOS(pred, new Error("Cliente não cadastrado")),
    ausenciaAfirmadaDaOS(() => false, new Error("Ordem de Serviço não cadastrada"))], [true, false, false], "só a ausência da OS");
});

Deno.test("A3/B1 provaDaExclusaoOs: recibos com despachos e VERSÃO lidos, ausentes e chaves sem repetição", () => {
  assertEq(provaDaExclusaoOs([{ id: "r1", despachos: 2, versao: 5 }, { id: "r2", despachos: 0, versao: 1 }], [7001, 7001], ["k", "k"]),
    { recibos: [{ id: "r1", despachos: 2, versao: 5 }, { id: "r2", despachos: 0, versao: 1 }], ausentes: [7001], chaves: ["k"] }, "forma da prova");
});

Deno.test("A3/B2 excluirOsLegada: ExcluirOS SÓ do espelho; reserva só CONSULTADA (também sem espelho); só a ausência AFIRMADA conta", async () => {
  const div = erpExclusao([{ pid: 8801, chave: "leg", cliente: 1 }, { pid: 8802, chave: "leg2", cliente: 1 }]);
  const rd = await excluirOsLegada(div.deps, 8801, 8802);
  assertEq([rd.ausentes, div.excluidas, rd.motivo?.includes("a reserva do pedido aponta para a OS 8802")], [[8801], [8801], true],
    "r1 P0 #4: a OS viva da reserva divergente NÃO é excluída — vira motivo");
  const divMorta = erpExclusao([{ pid: 8801, chave: "leg", cliente: 1 }]);
  assertEq([await excluirOsLegada(divMorta.deps, 8801, 8802), divMorta.excluidas], [{ ausentes: [8801, 8802], chaves: [], motivo: null }, [8801]], "reserva divergente já ausente: provada sem ExcluirOS");
  const mesmo = erpExclusao([{ pid: 8801, chave: "leg", cliente: 1 }]);
  assertEq([await excluirOsLegada(mesmo.deps, 8801, 8801), mesmo.excluidas], [{ ausentes: [8801], chaves: [], motivo: null }, [8801]], "espelho = reserva: um ExcluirOS só");
  const soReserva = erpExclusao([{ pid: 8802, chave: "leg2", cliente: 1 }]);
  const rs = await excluirOsLegada(soReserva.deps, null, 8802);
  assertEq([rs.ausentes, soReserva.excluidas, rs.motivo?.includes("8802")], [[], [], true],
    "r2 P0 #2: PID só na reserva (repetição sem espelho) NUNCA é excluído — viva vira motivo");
  const soReservaMorta = erpExclusao([]);
  assertEq((await excluirOsLegada(soReservaMorta.deps, null, 8802)).ausentes, [8802], "reserva sem espelho já ausente: provada");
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
  assertEq(await excluirOsLegada(cega.deps, null, null), { ausentes: [], chaves: [], motivo: null }, "sem PID local nem chave: nada a provar");
});

Deno.test("A3 r1 P0 #2 excluirOsLegada: reserva SEM PID — a chave é só consultada (ausente prova; OS achada viva NUNCA entra)", async () => {
  const vazio = erpExclusao([]);
  assertEq(await excluirOsLegada(vazio.deps, null, null, "leg-q", 1), { ausentes: [], chaves: ["leg-q"], motivo: null }, "chave ausente: provada");
  const criada = erpExclusao([{ pid: 8805, chave: "leg-q", cliente: 1 }]);
  const rc = await excluirOsLegada(criada.deps, null, null, "leg-q", 1);
  assertEq([rc, criada.excluidas.length], [{ ausentes: [], chaves: [], motivo: "a chave leg-q da reserva devolve a OS 8805, que segue no Omie" }, 0],
    "r2 P0 #1: OS criada pela chave sem PID gravado: não excluída e a chave FORA da prova (a lápide recusa)");
  const doEspelho = erpExclusao([{ pid: 8801, chave: "leg-q", cliente: 1 }]);
  const re = await excluirOsLegada(doEspelho.deps, 8801, null, "leg-q", 1);
  assertEq([re.ausentes, re.chaves, re.motivo], [[8801], ["leg-q"], null], "a chave é consultada DEPOIS do ExcluirOS do espelho: a OS dela era a do espelho, agora ausente → chave provada");
  const espelhoVivo = erpExclusao([{ pid: 8801, chave: "leg-q", cliente: 1 }], { excluirNaoApaga: true });
  const rv = await excluirOsLegada(espelhoVivo.deps, 8801, null, "leg-q", 1);
  assertEq([rv.ausentes, rv.chaves, rv.motivo?.includes("a OS 8801 segue no Omie")], [[], [], true], "espelho vivo: a chave que devolve a OS dele NÃO entra");
  const div = erpExclusao([{ pid: 8801, chave: "leg", cliente: 1 }, { pid: 8806, chave: "leg-q", cliente: 1 }]);
  const rd = await excluirOsLegada(div.deps, 8801, null, "leg-q", 1);
  assertEq([div.excluidas, rd.chaves, rd.motivo?.includes("a chave leg-q da reserva devolve a OS 8806")], [[8801], [], true], "achada ≠ espelho: não excluída, chave fora da prova");
  const cega = erpExclusao([]);
  cega.deps.consultarOS = () => Promise.reject(new Error("timeout"));
  const rcg = await excluirOsLegada(cega.deps, null, null, "leg-q", 1);
  assertEq([rcg.chaves, rcg.motivo?.includes("leg-q")], [[], true], "consulta da chave que falha: chave fora da prova, com motivo");
});
