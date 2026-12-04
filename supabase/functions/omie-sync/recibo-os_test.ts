// Testa o CÓDIGO REAL de recibo-os.ts no runtime real (Deno), com um ERP SIMULADO que retém a OS por chave mesmo
// quando a resposta se perde. Conta OS, despachos e confirmações.
// Roda com: deno test --no-remote supabase/functions/omie-sync/recibo-os_test.ts
import type { LinhaRecibo, ReciboEnvio } from "../_shared/recibo-conta.ts";
import { type ConfirmacaoOsArgs, type DepsReciboOs, enviarOsPorRecibo, itensOsConferemComRecibo, servicosDoRecibo } from "./recibo-os.ts";

function assertEq(a: unknown, b: unknown, msg: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`FALHOU: ${msg} — esperado ${jb}, veio ${ja}`);
}
async function lancaCom(f: () => Promise<unknown>, marca: string, msg: string) {
  try {
    await f();
  } catch (e) {
    const m = e instanceof Error ? e.message : String(e);
    if (!m.includes(marca)) throw new Error(`FALHOU: ${msg} — lançou outra coisa: ${m}`);
    return;
  }
  throw new Error(`FALHOU: ${msg} — não lançou`);
}

const CHAVE = "OS_82d8c002791d3a6a147305";
const S = (codigo: string | null, quantidade: number, unitario: number | null, descricao: string | null = null): LinhaRecibo => ({
  codigo, descricao, quantidade, unitario, desconto: 0, cor: null, x: {},
});
function recibo(linhas: LinhaRecibo[], total: string | null): ReciboEnvio {
  return {
    id: "rec-os", rascunho_id: "ras-1", account: "afiacao", seq: 1, estado: "aberta", versao: 1, chave_externa: CHAVE,
    sales_order_id: null, os_order_id: "00000000-0000-0000-0000-000000000001", cliente_conta: 555, linhas, condicoes: {},
    marca: "r1:x", total_enviado: total, total_completo: total !== null, erp_id: null, titular_user_id: "t", despachos: 0,
  };
}
const payloadDe = (linhas: LinhaRecibo[], cliente = 555, chave = CHAVE) => ({
  Cabecalho: { cCodIntOS: chave, nCodCli: cliente },
  ServicosPrestados: linhas.map((l) => l.codigo ? { nCodServico: Number(l.codigo), nQtde: l.quantidade, ...(l.unitario ? { nValUnit: l.unitario } : {}) } : { cDescServ: l.descricao, nQtde: l.quantidade, nValUnit: 0 }),
});

type Modo = "ok" | "perde_resposta" | "falha_antes" | "eco_ruim";
interface Os { nCodOS: number; cNumOS: string; nCodCli: number; servicos: unknown[]; total: number; cancelada: string }

function simulador(opts: { modos?: Modo[]; total?: number; consultaFalha?: boolean } = {}) {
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
    incluirOS: (payload) => {
      http++;
      const modo = modos.shift() ?? "ok";
      const cab = payload.Cabecalho as { cCodIntOS: string; nCodCli: number };
      if (modo === "falha_antes") return Promise.reject(new Error("Omie fora do ar"));
      // O texto da duplicidade da OS é desconhecido: qualquer fault.
      if (oss.has(cab.cCodIntOS)) return Promise.reject(new Error("SOAP-ERROR: código de integração repetido"));
      const os = { nCodOS: ++seq, cNumOS: String(seq), nCodCli: cab.nCodCli, servicos: payload.ServicosPrestados as unknown[], total: opts.total ?? 20.24, cancelada: "N" };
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
        Cabecalho: { nCodOS: os.nCodOS, cNumOS: os.cNumOS, cCodIntOS: chave, nCodCli: os.nCodCli, nValorTotal: os.total },
        ServicosPrestados: os.servicos,
        InfoCadastro: { cCancelada: os.cancelada },
      });
    },
    confirmarRecibo: (a) => {
      confirmacoes.push(a);
      const x = despachos.find((y) => y.id === a.p_despacho_id);
      if (x && x.desfecho === null) x.desfecho = a.p_desfecho;
      return Promise.resolve({ ok: true, estado: a.p_prova.veredito_local === "pendente" ? "despachada" : String(a.p_prova.veredito_local), valor_observado: a.p_valor_observado });
    },
  };
  return { deps, oss, despachos, confirmacoes, http: () => http };
}

const DOIS = [S("501", 2, 10.121)];

Deno.test("OS feliz: 1 OS, valor LIDO do ERP (20,24 = 2×10,121 arredondado por linha)", async () => {
  const s = simulador({ total: 20.24 });
  const r = await enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) });
  assertEq([s.oss.size, s.despachos.length, r.veredito_local, s.confirmacoes[0].p_valor_observado], [1, 1, "confirmada", "20.24"], "confirmada");
});

Deno.test("OS: resposta perdida → consulta pela chave reconcilia na MESMA chamada (1 OS)", async () => {
  const s = simulador({ modos: ["perde_resposta"], total: 20.24 });
  const r = await enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) });
  assertEq([s.oss.size, r.reconciliada, s.confirmacoes[0].p_desfecho, r.estado], [1, true, "duplicidade", "confirmada"], "reconcilia");
});

Deno.test("OS: falha sem OS no Omie → relança o erro ORIGINAL, despacho fecha como transporte, nada confirmado", async () => {
  const s = simulador({ modos: ["falha_antes"] });
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) }), "Omie fora do ar", "erro original");
  assertEq([s.despachos[0].desfecho, s.confirmacoes.length], ["erro_transporte", 0], "transporte");
});

Deno.test("OS: eco sem chave na inclusão → consulta comprova e reconcilia (nunca confia no 200 incompleto)", async () => {
  const s = simulador({ modos: ["eco_ruim"], total: 20.24 });
  const r = await enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) });
  assertEq([s.oss.size, r.reconciliada], [1, true], "reconciliada pela consulta");
});

Deno.test("OS: duplicidade CANCELADA → nada confirmado, despacho fecha como duplicidade", async () => {
  const s = simulador({ modos: ["perde_resposta", "ok"] });
  await enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) });
  s.oss.get(CHAVE)!.cancelada = "S";
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) }), "CANCELADA", "cancelada");
  assertEq([s.confirmacoes.length, s.despachos[1].desfecho], [1, "duplicidade"], "a 2ª não confirmou");
});

Deno.test("OS: falha ao gravar o despacho → zero chamadas externas", async () => {
  const s = simulador();
  s.deps.falharRegistro = true;
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) }), "registrar_despacho", "despacho");
  assertEq(s.http(), 0, "nenhum IncluirOS");
});

Deno.test("OS parcialmente a orçar: confere as linhas, mas NUNCA confirmada (pendente)", async () => {
  const L = [S("501", 2, 10.121), S(null, 1, null, "Faca especial")];
  const s = simulador({ total: 20.24 });
  const r = await enviarOsPorRecibo(s.deps, { recibo: recibo(L, null), payload: payloadDe(L) });
  assertEq([r.veredito_local, r.estado], ["pendente", "despachada"], "a orçar fica pendente");
});

Deno.test("OS: valor do ERP ≠ recibo → divergente (o enviado nunca é o confirmado)", async () => {
  const s = simulador({ total: 20.25 });
  const r = await enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) });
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
  const r = await enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) });
  assertEq([r.veredito_local, s.confirmacoes[0].p_valor_observado, s.confirmacoes[0].p_erp_id > 0], ["pendente", null, true], "pendente com PID");
});

Deno.test("OS: payload com chave ou cliente ≠ recibo recusa antes do despacho", async () => {
  const s = simulador();
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS, 555, "OS_outra") }), "chave do recibo", "chave");
  await lancaCom(() => enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS, 999) }), "cliente do recibo", "cliente");
  assertEq([s.despachos.length, s.http()], [0, 0], "nada");
});

Deno.test("itens da OS × recibo: código, avulso por descrição, sem preço = a orçar, multiconjunto", () => {
  const L = [S("501", 2, 10.121), S(null, 1, null, "Faca especial")];
  const it = [{ omie_codigo_servico: 501, category: "Serra", quantity: 2, unitPrice: 10.121 }, { category: "Faca especial", quantity: 1 }];
  assertEq(itensOsConferemComRecibo(it, L), true, "confere");
  assertEq(itensOsConferemComRecibo([it[0], { ...it[1], category: "Faca comum" }], L), false, "descrição ≠");
  assertEq(itensOsConferemComRecibo([{ ...it[0], quantity: 3 }, it[1]], L), false, "quantidade ≠");
  assertEq(itensOsConferemComRecibo([it[0], it[0]], [L[0], L[0]]), true, "[A,A] = [A,A]");
  assertEq(itensOsConferemComRecibo([it[0], it[1]], [L[0], L[0]]), false, "[A,B] ≠ [A,A]");
});

Deno.test("OS: número comercial da consulta ('00903') quando a inclusão não traz", async () => {
  const s = simulador({ modos: ["eco_ruim"], total: 20.24 });
  const consultar = s.deps.consultarOS;
  s.deps.consultarOS = async (k) => {
    const c = (await consultar(k)) as { Cabecalho: Record<string, unknown> };
    c.Cabecalho.cNumOS = "00903";
    return c;
  };
  const r = await enviarOsPorRecibo(s.deps, { recibo: recibo(DOIS, "20.24"), payload: payloadDe(DOIS) });
  assertEq([r.cNumOS, s.confirmacoes[0].p_erp_numero], ["00903", "00903"], "número da consulta");
});

Deno.test("serviços do recibo: avulso de R$ 30 vai com 30 (não 0); cadastrado sem preço omite o unitário", () => {
  const sv = servicosDoRecibo([S(null, 1, 30, "Faca especial"), S("501", 2, null), S("502", 1, 10.121)]);
  assertEq([sv[0].nValUnit, sv[0].cDescServ, "nValUnit" in sv[1], sv[2].nValUnit], [30, "Faca especial", false, 10.121], "unitários congelados");
});
