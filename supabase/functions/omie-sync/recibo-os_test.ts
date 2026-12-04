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
  enviarOsPorRecibo,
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
interface Os { nCodOS: number; cNumOS: string; nCodCli: number; servicos: unknown[]; total: number; cancelada: string; parcelas: unknown[]; nQtdeParc: unknown }

function simulador(opts: { modos?: Modo[]; total?: number; numero?: string } = {}) {
  const modos = [...(opts.modos ?? ["ok"])];
  const oss = new Map<string, Os>();
  const despachos: Array<{ id: string; desfecho: string | null }> = [];
  const confirmacoes: ConfirmacaoOsArgs[] = [];
  let http = 0, seq = 7000;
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
      };
      oss.set(cab.cCodIntOS, os);
      if (modo === "perde_resposta") return Promise.reject(new Error("timeout: resposta do IncluirOS perdida"));
      if (modo === "eco_ruim") return Promise.resolve({ nCodOS: os.nCodOS });
      return Promise.resolve({ nCodOS: os.nCodOS, cNumOS: os.cNumOS, cCodIntOS: cab.cCodIntOS });
    },
    consultarOS: (chave) => {
      if (deps.consultaFalha) return Promise.reject(new Error("Omie fora do ar na consulta"));
      const os = oss.get(chave);
      if (!os) return Promise.reject(new Error("Ordem de Serviço não cadastrada"));
      return Promise.resolve({
        Cabecalho: { nCodOS: os.nCodOS, cNumOS: os.cNumOS, cCodIntOS: chave, nCodCli: os.nCodCli, nValorTotal: os.total, nQtdeParc: os.nQtdeParc },
        ServicosPrestados: os.servicos,
        Parcelas: os.parcelas,
        InfoCadastro: { cCancelada: os.cancelada },
      });
    },
    osAusente: (e) => /n[aã]o cadastrad/i.test(e instanceof Error ? e.message : String(e)),
    confirmarRecibo: (a) => {
      confirmacoes.push(a);
      const x = despachos.find((y) => y.id === a.p_despacho_id);
      if (x && x.desfecho === null) x.desfecho = a.p_desfecho;
      return Promise.resolve({
        ok: true, estado: a.p_prova.veredito_local === "pendente" ? "despachada" : String(a.p_prova.veredito_local),
        erp_numero: a.p_erp_numero, valor_observado: a.p_valor_observado,
      });
    },
  };
  return { deps, oss, despachos, confirmacoes, http: () => http };
}

/** O recibo como o banco o devolve DEPOIS de uma confirmação (o próximo reenvio lê este). */
function depois(r: ReciboEnvio, c: ConfirmacaoOsArgs, estado: string): ReciboEnvio {
  return { ...r, estado, erp_id: c.p_erp_id, erp_numero: c.p_erp_numero, ...({ valor_observado: c.p_valor_observado } as object), despachos: 1 };
}

/** Banco local simulado: espelho, reserva e orders, com a semântica do upsert que ignora duplicata. */
function bancoLocal() {
  const espelho = new Map<string, Record<string, unknown>>();
  const reserva = new Map<string, Record<string, unknown>>([[ORDER, { chave_integracao: CHAVE, omie_codigo_os: null, omie_numero_os: null }]]);
  const orders = new Map<string, Record<string, unknown>>();
  const deps: DepsRegistroLocalOs = {
    inserirEspelho: (l) => {
      if (!espelho.has(String(l.order_id))) espelho.set(String(l.order_id), { ...l });
      return Promise.resolve();
    },
    atualizarEspelho: (id, pid, campos) => {
      const e = espelho.get(id);
      if (!e || e.omie_codigo_os !== pid) return Promise.resolve(0);
      Object.assign(e, campos);
      return Promise.resolve(1);
    },
    atualizarNumeroReserva: (id, chave, pid, numero) => {
      const r = reserva.get(id);
      if (!r || r.chave_integracao !== chave || r.omie_codigo_os !== pid) return Promise.resolve(0);
      r.omie_numero_os = numero;
      return Promise.resolve(1);
    },
    inserirPedido: (l) => {
      if (!orders.has(String(l.id))) orders.set(String(l.id), { ...l });
      return Promise.resolve();
    },
    atualizarTotalPedido: (id, titular, total) => {
      const o = orders.get(id);
      if (!o || o.user_id !== titular) return Promise.resolve(0);
      o.total = total;
      return Promise.resolve(1);
    },
  };
  return { deps, espelho, reserva, orders };
}

const DOIS = [S("501", 2, 10.121)];
const TRINTA = [S("501", 1, 30)];

Deno.test("OS feliz: 1 OS, valor LIDO do ERP (20,24 = 2×10,121 arredondado por linha)", async () => {
  const s = simulador({ total: 20.24 });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  assertEq([s.oss.size, s.despachos.length, r.veredito_local, s.confirmacoes[0].p_valor_observado, r.primeiro], [1, 1, "confirmada", "20.24", true], "confirmada");
});

Deno.test("OS: resposta perdida → consulta pela chave reconcilia na MESMA chamada (1 OS)", async () => {
  const s = simulador({ modos: ["perde_resposta"], total: 20.24 });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  assertEq([s.oss.size, r.reconciliada, s.confirmacoes[0].p_desfecho, r.estado, r.primeiro], [1, true, "duplicidade", "confirmada", false], "reconcilia");
});

Deno.test("OS: falha sem OS no Omie → relança o erro ORIGINAL, despacho fecha como transporte, nada confirmado", async () => {
  const s = simulador({ modos: ["falha_antes"] });
  const r0 = recibo(DOIS, "20.24");
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) }), "Omie fora do ar", "erro original");
  assertEq([s.despachos[0].desfecho, s.confirmacoes.length], ["erro_transporte", 0], "transporte");
});

Deno.test("OS: eco sem chave na inclusão → consulta comprova e reconcilia (nunca confia no 200 incompleto)", async () => {
  const s = simulador({ modos: ["eco_ruim"], total: 20.24 });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  assertEq([s.oss.size, r.reconciliada], [1, true], "reconciliada pela consulta");
});

Deno.test("OS: duplicidade CANCELADA → nada confirmado, despacho fecha como duplicidade", async () => {
  const s = simulador({ modos: ["perde_resposta", "ok"] });
  const r0 = recibo(DOIS, "20.24");
  s.deps.consultaFalha = true;
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) }), "timeout", "1ª sem prova");
  s.deps.consultaFalha = false;
  s.oss.get(CHAVE)!.cancelada = "S";
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: { ...r0, estado: "despachada" }, payload: payloadDe(r0) }), "CANCELADA", "cancelada");
  assertEq([s.confirmacoes.length, s.despachos[1].desfecho], [0, "duplicidade"], "a 2ª não confirmou");
});

Deno.test("OS: falha ao gravar o despacho → zero chamadas externas", async () => {
  const s = simulador();
  s.deps.falharRegistro = true;
  const r0 = recibo(DOIS, "20.24");
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) }), "registrar_despacho", "despacho");
  assertEq(s.http(), 0, "nenhum IncluirOS");
});

Deno.test("OS parcialmente a orçar: confere as linhas, mas NUNCA confirmada (pendente)", async () => {
  const L = [S("501", 2, 10.121), S(null, 1, null, "Faca especial")];
  const s = simulador({ total: 20.24 });
  const r0 = recibo(L, null);
  const r = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  assertEq([r.veredito_local, r.estado], ["pendente", "despachada"], "a orçar fica pendente");
});

Deno.test("OS: valor do ERP ≠ recibo → divergente (o enviado nunca é o confirmado)", async () => {
  const s = simulador({ total: 20.25 });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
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
  const r = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  assertEq([r.veredito_local, s.confirmacoes[0].p_valor_observado, s.confirmacoes[0].p_erp_id > 0], ["pendente", null, true], "pendente com PID");
});

Deno.test("OS: payload com chave ou cliente ≠ recibo recusa antes do despacho", async () => {
  const s = simulador();
  const r0 = recibo(DOIS, "20.24");
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0, { chave: "OS_outra" }) }), "chave do recibo", "chave");
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0, { cliente: 999 }) }), "cliente do recibo", "cliente");
  assertEq([s.despachos.length, s.http()], [0, 0], "nada");
});

Deno.test("OS: número comercial da consulta ('00903') quando a inclusão não traz", async () => {
  const s = simulador({ modos: ["eco_ruim"], total: 20.24, numero: "00903" });
  const r0 = recibo(DOIS, "20.24");
  const r = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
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
  const r = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  assertEq([r.veredito_local, r.estado, s.confirmacoes[0].p_valor_observado], ["pendente", "despachada", null], "parcela errada não confirma");
});

Deno.test("#1 conferência das parcelas: ordem por nParcela, fração de centavo e quantidade", () => {
  const r0 = recibo([S("501", 1, 30.01)], "30.01", { condicoes: { payment_method: "30_60dd" } });
  const c = (parcelas: unknown[], n?: number) => ({ Cabecalho: { nQtdeParc: n ?? parcelas.length }, Parcelas: parcelas });
  assertEq(conferirParcelasOs(r0, c([{ nParcela: 2, nValor: 15.01 }, { nParcela: 1, nValor: 15 }])), null, "fora de ordem confere");
  assertEq(conferirParcelasOs(r0, c([{ nParcela: 1, nValor: 15.01 }, { nParcela: 2, nValor: 15 }])) !== null, true, "trocadas não conferem");
  assertEq(conferirParcelasOs(r0, c([{ nParcela: 1, nValor: 30.01 }])) !== null, true, "1 parcela não confere");
  assertEq(conferirParcelasOs(r0, c([{ nParcela: 1, nValor: 15.000001 }, { nParcela: 2, nValor: 15.01 }])) !== null, true, "fração de centavo");
  assertEq(conferirParcelasOs(r0, { Cabecalho: {} }) !== null, true, "sem Parcelas é inconclusiva");
});

// ── Codex r2 #2: releitura de PID pendente ATUALIZA total e número ──────────────────────────────────────────────

Deno.test("#2 releitura: 1ª consulta falha (pendente), 2ª comprova '00042' e R$ 30 — sem IncluirOS, total e número atualizados", async () => {
  const s = simulador({ total: 30, numero: "00042" });
  const db = bancoLocal();
  const r0 = recibo(TRINTA, "30.00");
  // 1ª: a inclusão volta SEM número e a releitura falha.
  const incluir = s.deps.incluirOS;
  s.deps.incluirOS = async (p) => {
    await incluir(p);
    s.deps.consultaFalha = true;
    const os = s.oss.get(CHAVE)!;
    return { nCodOS: os.nCodOS, cCodIntOS: CHAVE };
  };
  const d1 = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  db.reserva.get(ORDER)!.omie_codigo_os = d1.nCodOS;   // o confirmar_recibo vinculou a reserva com o número = chave
  db.reserva.get(ORDER)!.omie_numero_os = d1.cNumOS;
  await registrarLocalOs(db.deps, { orderId: ORDER, recibo: r0, desfecho: d1, pedido: { status: "pedido_recebido" } });
  assertEq([d1.estado, d1.cNumOS, db.orders.get(ORDER)!.total, db.espelho.get(ORDER)!.omie_numero_os], ["despachada", CHAVE, 30, CHAVE], "1ª pendente com o total congelado");
  // 2ª: o recibo agora tem o PID; a consulta volta.
  s.deps.consultaFalha = false;
  const r1 = depois(r0, s.confirmacoes[0], "despachada");
  const http = s.http();
  const d2 = await enviarOsPorRecibo(s.deps, { recibo: r1, payload: payloadDe(r1) });
  await registrarLocalOs(db.deps, { orderId: ORDER, recibo: r1, desfecho: d2, pedido: { status: "pedido_recebido" } });
  assertEq(
    [s.http(), s.despachos.length, d2.estado, d2.cNumOS, s.confirmacoes[1].p_despacho_id, s.confirmacoes[1].p_desfecho],
    [http, 1, "confirmada", "00042", "d1", "duplicidade"],
    "releitura sem reinclusão nem despacho novo",
  );
  assertEq(
    [db.orders.get(ORDER)!.total, db.espelho.get(ORDER)!.omie_numero_os, db.reserva.get(ORDER)!.omie_numero_os],
    [30, "00042", "00042"],
    "total e número observados no local",
  );
});

Deno.test("#2 registro local: valor observado ≠ total antigo atualiza orders (o upsert que ignora duplicata não basta)", async () => {
  const db = bancoLocal();
  const r0 = recibo(TRINTA, "30.00", { estado: "despachada", erp_id: 7001 });
  db.orders.set(ORDER, { id: ORDER, user_id: "tit-A", total: 0 });
  const d = { nCodOS: 7001, cNumOS: "00042", estado: "confirmada", veredito_local: null, valor_observado: "30.00", reconciliada: true, primeiro: false, payloadEnviado: null };
  await registrarLocalOs(db.deps, { orderId: ORDER, recibo: r0, desfecho: d, pedido: {} });
  assertEq(db.orders.get(ORDER)!.total, 30, "total observado");
});

Deno.test("#2 registro local: espelho de OUTRA OS ou pedido de OUTRO titular → lança (não sobrescreve)", async () => {
  const d = { nCodOS: 7001, cNumOS: "00042", estado: "confirmada", veredito_local: null, valor_observado: "30.00", reconciliada: true, primeiro: false, payloadEnviado: null };
  const r0 = recibo(TRINTA, "30.00", { estado: "confirmada", erp_id: 7001 });
  const db = bancoLocal();
  db.espelho.set(ORDER, { order_id: ORDER, omie_codigo_os: 9999 });
  await lancaCom(() => registrarLocalOs(db.deps, { orderId: ORDER, recibo: r0, desfecho: d, pedido: {} }), "aponta para outra OS", "outra OS");
  const db2 = bancoLocal();
  db2.orders.set(ORDER, { id: ORDER, user_id: "tit-B", total: 0 });
  await lancaCom(() => registrarLocalOs(db2.deps, { orderId: ORDER, recibo: r0, desfecho: d, pedido: {} }), "outro cliente", "outro titular");
});

// ── Codex r2 #3: divergente TEM registro local ──────────────────────────────────────────────────────────────────

Deno.test("#3 divergente (R$ 0,01 a mais) → espelho e orders gravados com o PID e o valor OBSERVADO", async () => {
  const s = simulador({ total: 30.01 });
  const db = bancoLocal();
  const r0 = recibo(TRINTA, "30.00");
  const d = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  db.reserva.get(ORDER)!.omie_codigo_os = d.nCodOS;
  await registrarLocalOs(db.deps, { orderId: ORDER, recibo: r0, desfecho: d, pedido: { status: "pedido_recebido" } });
  const esp = db.espelho.get(ORDER)!;
  assertEq(
    [d.estado, esp.omie_codigo_os, (esp.resposta_omie as Record<string, unknown>).estado, db.orders.get(ORDER)!.total, db.orders.get(ORDER)!.user_id],
    ["divergente", d.nCodOS, "divergente", 30.01, "tit-A"],
    "divergente registrada",
  );
});

Deno.test("#3 divergente terminal com tabelas locais vazias → completa o registro sem despacho nem confirmação", async () => {
  const s = simulador({ total: 30.01 });
  const r0 = recibo(TRINTA, "30.00");
  await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  const r1 = depois(r0, s.confirmacoes[0], "divergente");
  const db = bancoLocal();
  const http = s.http();
  const d = await enviarOsPorRecibo(s.deps, { recibo: r1, payload: payloadDe(r1) });
  await registrarLocalOs(db.deps, { orderId: ORDER, recibo: r1, desfecho: d, pedido: {} });
  assertEq([s.http(), s.despachos.length, s.confirmacoes.length, d.estado, db.orders.get(ORDER)!.total], [http, 1, 1, "divergente", 30.01], "recomposta");
});

// ── Codex r2 #4: OS excluída não ressuscita; PID conhecido nunca reinclui ───────────────────────────────────────

Deno.test("#4 confirmada + OS EXCLUÍDA no Omie → os_excluida, nada recomposto", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  const r1 = depois(r0, s.confirmacoes[0], "confirmada");
  s.oss.delete(CHAVE);   // delete_order bem-sucedido no Omie
  const e = await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: r1, payload: payloadDe(r1) }), "excluída", "excluída");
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
  await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  s.deps.consultaFalha = false;
  s.oss.delete(CHAVE);
  const r1 = depois(r0, s.confirmacoes[0], "despachada");
  const e = await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: r1, payload: payloadDe(r1) }), "excluída", "excluída");
  assertEq([e instanceof OsAcaoNoOmieError && e.motivo, s.http(), s.despachos.length], ["os_excluida", 1, 1], "nada reincluído");
});

Deno.test("#4 PID do recibo ≠ PID que a chave devolve, ou consulta que falha → lança sem recompor", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  const r1 = { ...depois(r0, s.confirmacoes[0], "confirmada"), erp_id: 1 };
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: r1, payload: payloadDe(r1) }), "difere", "outro PID");
  s.deps.consultaFalha = true;
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: depois(r0, s.confirmacoes[0], "confirmada"), payload: payloadDe(r0) }), "Não deu para conferir", "consulta falhou");
});

Deno.test("#4 confirmada + OS CANCELADA → os_cancelada", async () => {
  const s = simulador({ total: 30 });
  const r0 = recibo(TRINTA, "30.00");
  await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
  s.oss.get(CHAVE)!.cancelada = "S";
  const e = await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: depois(r0, s.confirmacoes[0], "confirmada"), payload: payloadDe(r0) }), "CANCELADA", "cancelada");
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
  const r = await enviarOsPorRecibo(s.deps, { recibo: r0, payload: payloadDe(r0) });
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
