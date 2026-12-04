// Testa o CÓDIGO REAL de recibo-pv.ts no runtime real (Deno), com um ERP SIMULADO que retém o documento por chave
// mesmo quando a resposta se perde. Conta documentos, despachos e confirmações.
// Roda com: deno test --no-remote supabase/functions/omie-vendas-sync/recibo-pv_test.ts
import type { LinhaRecibo, ReciboEnvio } from "../_shared/recibo-conta.ts";
import {
  type ConfirmacaoArgs,
  type DepsReciboPv,
  ehDuplicidadeDoPedido,
  enviarPvPorRecibo,
  reconciliarPvPorRecibo,
} from "./recibo-pv.ts";

function assert(cond: unknown, msg: string): asserts cond {
  if (!cond) throw new Error(`FALHOU: ${msg}`);
}
function assertEq(a: unknown, b: unknown, msg: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`FALHOU: ${msg} — esperado ${jb}, veio ${ja}`);
}
async function lancaCom(f: () => Promise<unknown>, marca: string, msg: string) {
  try {
    await f();
  } catch (e) {
    const m = e instanceof Error ? e.message : String((e as { message?: string })?.message ?? e);
    if (!m.includes(marca)) throw new Error(`FALHOU: ${msg} — lançou outra coisa: ${m}`);
    return;
  }
  throw new Error(`FALHOU: ${msg} — não lançou`);
}

const SO = "11111111-1111-1111-1111-111111111111";
const CHAVE = `PV_${SO}`;
const L = (codigo: string, quantidade: number, unitario: number): LinhaRecibo => ({
  codigo, descricao: null, quantidade, unitario, desconto: 0, cor: null, x: {},
});
function recibo(linhas: LinhaRecibo[], total: string): ReciboEnvio {
  return {
    id: "rec-1", rascunho_id: "ras-1", account: "oben", seq: 1, estado: "aberta", versao: 1, chave_externa: CHAVE,
    sales_order_id: SO, os_order_id: null, cliente_conta: 1001, linhas, condicoes: {}, marca: "r1:x",
    total_enviado: total, total_completo: true, erp_id: null, titular_user_id: "t", despachos: 0,
  };
}
function payloadDe(linhas: LinhaRecibo[], cliente = 1001, chave = CHAVE) {
  return {
    cabecalho: { codigo_pedido_integracao: chave, codigo_cliente: cliente },
    det: linhas.map((l) => ({ produto: { codigo_produto: Number(l.codigo), quantidade: l.quantidade, valor_unitario: l.unitario } })),
  };
}

type Modo = "ok" | "perde_resposta" | "rate_limit" | "falha_antes";
interface Doc { codigo_pedido: number; codigo_cliente: number; det: unknown[]; total: number; cancelado: string }

/** ERP simulado: guarda o documento por chave; `perde_resposta` cria e NÃO devolve. Banco simulado: despachos e
 *  confirmações. */
function simulador(opts: { modos?: Modo[]; confirmarFalha?: Array<null | { code: string; message: string }>; totalErp?: (det: unknown[]) => number } = {}) {
  const modos = [...(opts.modos ?? ["ok"])];
  const falhasConf = [...(opts.confirmarFalha ?? [])];
  const docs = new Map<string, Doc>();
  const despachos: Array<{ id: string; desfecho: string | null }> = [];
  const confirmacoes: ConfirmacaoArgs[] = [];
  let http = 0;
  let seqPid = 9000;
  const deps: DepsReciboPv & { falharRegistro?: boolean } = {
    registrarDespacho: (_r) => {
      if (deps.falharRegistro) return Promise.reject(new Error("registrar_despacho falhou (banco fora)"));
      const id = `d${despachos.length + 1}`;
      despachos.push({ id, desfecho: null });
      return Promise.resolve(id);
    },
    concluirDespacho: (id, desfecho) => {
      const d = despachos.find((x) => x.id === id);
      if (d && d.desfecho === null) d.desfecho = desfecho;
      return Promise.resolve();
    },
    incluirPedido: async (payload, antesDeReenviar) => {
      const modo = modos.shift() ?? "ok";
      const cab = payload.cabecalho as { codigo_pedido_integracao: string; codigo_cliente: number };
      if (modo === "rate_limit") {
        http++;                                  // 1ª tentativa recebeu fault de rate-limit (nada criado)
        await antesDeReenviar();
      }
      http++;
      if (modo === "falha_antes") throw new Error("Omie fora do ar (sem resposta)");
      if (docs.has(cab.codigo_pedido_integracao)) throw new Error("Pedido já cadastrado para o código de integração");
      const det = payload.det as unknown[];
      const total = (opts.totalErp ?? ((d: unknown[]) =>
        d.reduce<number>((s, e) => {
          const p = (e as { produto: { quantidade: number; valor_unitario: number } }).produto;
          return s + Math.round(p.quantidade * p.valor_unitario * 100) / 100;
        }, 0)))(det);
      const doc = { codigo_pedido: ++seqPid, codigo_cliente: cab.codigo_cliente, det, total, cancelado: "N" };
      docs.set(cab.codigo_pedido_integracao, doc);
      if (modo === "perde_resposta") throw new Error("timeout: a resposta do IncluirPedido se perdeu");
      return { codigo_pedido: doc.codigo_pedido, numero_pedido: String(doc.codigo_pedido) };
    },
    consultarPedido: (chave) => {
      const d = docs.get(chave);
      if (!d) return Promise.reject(new Error("Não existem registros para a página [1]!"));
      return Promise.resolve({
        pedido_venda_produto: {
          cabecalho: { codigo_pedido: d.codigo_pedido, numero_pedido: String(d.codigo_pedido), codigo_cliente: d.codigo_cliente, codigo_pedido_integracao: chave },
          det: d.det,
          total_pedido: { valor_total_pedido: d.total },
          infoCadastro: { cancelado: d.cancelado },
        },
      });
    },
    confirmarRecibo: (args) => {
      const f = falhasConf.shift();
      if (f) return Promise.reject(f);
      confirmacoes.push(args);
      const d = despachos.find((x) => x.id === args.p_despacho_id);
      if (d && d.desfecho === null) d.desfecho = args.p_desfecho;
      return Promise.resolve({ ok: true, estado: (args.p_prova.veredito_local === "pendente" ? "despachada" : args.p_prova.veredito_local) as string, valor_observado: args.p_valor_observado, total_enviado: "30.01" });
    },
    ehDuplicidade: (e) => /já cadastrad/.test(e instanceof Error ? e.message : ""),
    cancelado: (c) => (c as { pedido_venda_produto?: { infoCadastro?: { cancelado?: string } } })?.pedido_venda_produto?.infoCadastro?.cancelado !== "N",
    payloadReconciliado: (c) => ({ reconciliado_de: (c as { pedido_venda_produto: { cabecalho: unknown } }).pedido_venda_produto.cabecalho }),
  };
  return { deps, docs, despachos, confirmacoes, http: () => http };
}

const AB = [L("101", 2, 10.0026), L("102", 1, 9.9974)];

Deno.test("caminho feliz: 1 documento, 1 despacho, valor LIDO do ERP confirmado (30,01)", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  assertEq([s.docs.size, s.despachos.length, s.http()], [1, 1, 1], "documentos/despachos/HTTP");
  assertEq(r.veredito_local, "confirmada", "veredito");
  assertEq(s.confirmacoes[0].p_valor_observado, "30.01", "valor observado = o do ConsultarPedido");
  assertEq(s.confirmacoes[0].p_desfecho, "criado", "desfecho");
});

Deno.test("resposta perdida + reenvio sob a MESMA chave: um documento, dois despachos, reconcilia", async () => {
  const s = simulador({ modos: ["perde_resposta", "ok"], totalErp: () => 30.01 });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "1ª chamada perde a resposta");
  assertEq(s.despachos[0].desfecho, "erro_transporte", "despacho sem prova de criação fecha como transporte");
  const r = await enviarPvPorRecibo(s.deps, { recibo: { ...recibo(AB, "30.01"), estado: "despachada" }, payload: payloadDe(AB) });
  assertEq([s.docs.size, s.despachos.length], [1, 2], "um documento só");
  assertEq([r.reconciliado, s.confirmacoes[0].p_desfecho, r.veredito_local], [true, "duplicidade", "confirmada"], "reconcilia");
});

Deno.test("PGRST202 após a criação = pendência recuperável pela chave original (sem fallback legado)", async () => {
  const s = simulador({ confirmarFalha: [{ code: "PGRST202", message: "Could not find the function public.confirmar_recibo" }], totalErp: () => 30.01 });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "confirmar_recibo", "sem a RPC lança");
  assertEq([s.docs.size, s.confirmacoes.length], [1, 0], "PV existe, nada confirmado");
  const r = await enviarPvPorRecibo(s.deps, { recibo: { ...recibo(AB, "30.01"), estado: "despachada" }, payload: payloadDe(AB) });
  assertEq([s.docs.size, r.reconciliado, r.veredito_local], [1, true, "confirmada"], "o reenvio pela mesma chave conclui sem 2º PV");
});

Deno.test("falha ao gravar o despacho → zero chamadas externas", async () => {
  const s = simulador();
  s.deps.falharRegistro = true;
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "registrar_despacho falhou", "despacho falhou");
  assertEq([s.http(), s.docs.size], [0, 0], "nenhum IncluirPedido");
});

Deno.test("reenvio interno do rate-limit: cada HTTP real tem o seu despacho", async () => {
  const s = simulador({ modos: ["rate_limit"], totalErp: () => 30.01 });
  await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  assertEq([s.http(), s.despachos.length], [2, 2], "2 HTTP = 2 despachos");
  assertEq(s.despachos.map((d) => d.desfecho), ["recusado", "criado"], "o recusado fecha antes do reenvio");
});

Deno.test("duplicidade de PV CANCELADO ou de outro cliente: nada confirmado", async () => {
  const s = simulador({ modos: ["perde_resposta", "ok"] });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "cria e perde");
  s.docs.get(CHAVE)!.cancelado = "S";
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "CANCELADO", "cancelado vence");
  assertEq([s.confirmacoes.length, s.despachos[1].desfecho], [0, "duplicidade"], "sem confirmação; despacho não vira ausência");
  s.docs.get(CHAVE)!.cancelado = "N";
  s.docs.get(CHAVE)!.codigo_cliente = 7777;
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "outro cliente", "cliente ≠");
  assertEq(s.confirmacoes.length, 0, "nada confirmado");
});

Deno.test("documento antigo [A,B,B] reconciliado contra recibo [A,A,B] → divergente (multiconjunto)", async () => {
  const A = L("101", 1, 5), B = L("102", 1, 5);
  const s = simulador({ modos: ["perde_resposta", "ok"], totalErp: () => 15 });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo([A, B, B], "15.00"), payload: payloadDe([A, B, B]) }), "se perdeu", "1ª versão");
  const r = await enviarPvPorRecibo(s.deps, { recibo: { ...recibo([A, A, B], "15.00"), seq: 2 }, payload: payloadDe([A, A, B]) });
  assertEq([s.docs.size, r.veredito_local], [1, "divergente"], "um documento, divergente");
});

Deno.test("consulta falha depois da criação → PID gravado, leitura inconclusiva (pendente, nunca confirmada)", async () => {
  const s = simulador();
  const consultar = s.deps.consultarPedido;
  s.deps.consultarPedido = () => Promise.reject(new Error("Omie fora do ar na consulta"));
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  s.deps.consultarPedido = consultar;
  assertEq([r.veredito_local, s.confirmacoes[0].p_valor_observado, s.confirmacoes[0].p_linhas_erp], ["pendente", null, null], "pendente");
  assert(s.confirmacoes[0].p_erp_id > 0, "o PID foi para o write-back");
  assertEq((s.confirmacoes[0].p_omie_response as { reconciled?: boolean }).reconciled, undefined, "sem leitura, o ATP fica no carrinho");
});

Deno.test("PV criado com divergência na 1ª inclusão: o ATP ajusta a reserva pelo que o Omie TEM (reconciled + consulta)", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  const consultar = s.deps.consultarPedido;
  // o Omie gravou 2× o item 102 (uma unidade reservada no carrinho)
  s.deps.consultarPedido = async (chave) => {
    const c = await consultar(chave) as { pedido_venda_produto: { det: unknown[] } };
    c.pedido_venda_produto.det = [...c.pedido_venda_produto.det, c.pedido_venda_produto.det[1]];
    return c;
  };
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  const resp = s.confirmacoes[0].p_omie_response as { reconciled?: boolean; consulta?: { pedido_venda_produto: { det: unknown[] } } };
  assertEq([r.veredito_local, s.confirmacoes[0].p_desfecho, resp.reconciled], ["divergente", "criado", true], "divergente, reconciled");
  assertEq(resp.consulta?.pedido_venda_produto.det.length, 3, "o ATP lê os itens da consulta validada");
  assert("cabecalho" in (s.confirmacoes[0].p_omie_payload as Record<string, unknown>), "o payload gravado é o ENVIADO");
});

Deno.test("payload com chave ou cliente ≠ do recibo: recusa ANTES do despacho", async () => {
  const s = simulador();
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB, 1001, "PV_outro") }), "chave do recibo", "chave");
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB, 2002) }), "cliente do recibo", "cliente");
  assertEq([s.despachos.length, s.http()], [0, 0], "nada despachado");
});

Deno.test("valor do ERP ao centavo ≠ recibo (30,00 × 30,01) → divergente: o enviado nunca é o confirmado", async () => {
  const s = simulador({ totalErp: () => 30.0 });
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  assertEq([r.veredito_local, s.confirmacoes[0].p_valor_observado], ["divergente", "30.00"], "divergente com o valor LIDO");
});

Deno.test("número comercial: a inclusão omite e a consulta traz '00317' → grava '00317' (nunca a chave)", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  const incluir = s.deps.incluirPedido, consultar = s.deps.consultarPedido;
  s.deps.incluirPedido = async (p, h) => ({ codigo_pedido: ((await incluir(p, h)) as { codigo_pedido: number }).codigo_pedido });
  s.deps.consultarPedido = async (k) => {
    const c = (await consultar(k)) as { pedido_venda_produto: { cabecalho: Record<string, unknown> } };
    c.pedido_venda_produto.cabecalho.numero_pedido = "00317";
    return c;
  };
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  assertEq([s.confirmacoes[0].p_erp_numero, r.omie_numero_pedido], ["00317", "00317"], "número da consulta");
});

Deno.test("recuperação do recibo despachado: PV existe → confirma sem IncluirPedido; não existe → null sem efeito", async () => {
  const s = simulador({ modos: ["perde_resposta"], totalErp: () => 30.01 });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "cria e perde");
  const httpAntes = s.http();
  const r = await reconciliarPvPorRecibo(s.deps, { ...recibo(AB, "30.01"), estado: "despachada" });
  assertEq([r?.veredito_local, r?.reconciliado, s.http() - httpAntes, s.docs.size], ["confirmada", true, 0, 1], "concluiu sem novo HTTP de inclusão");
  const vazio = simulador();
  assertEq([await reconciliarPvPorRecibo(vazio.deps, recibo(AB, "30.01")), vazio.despachos.length], [null, 0], "sem PV: nada gravado");
});

Deno.test("recuperação com consulta que não comprova o PV (outra chave ecoada): lança SEM abrir despacho", async () => {
  const s = simulador({ modos: ["perde_resposta"], totalErp: () => 30.01 });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "cria e perde");
  const consultar = s.deps.consultarPedido;
  s.deps.consultarPedido = async (k) => {
    const c = (await consultar(k)) as { pedido_venda_produto: { cabecalho: Record<string, unknown> } };
    c.pedido_venda_produto.cabecalho.codigo_pedido_integracao = "PV_outro";
    return c;
  };
  const antes = s.despachos.length;
  await lancaCom(() => reconciliarPvPorRecibo(s.deps, { ...recibo(AB, "30.01"), estado: "despachada" }), "ecoou outra chave", "chave errada");
  assertEq([s.despachos.length - antes, s.confirmacoes.length], [0, 0], "nenhum despacho nem confirmação");
});

Deno.test("reenvio: número '00317' já conhecido do MESMO PID e a consulta não o repete → mantém '00317' (nunca a chave)", async () => {
  const s = simulador({ modos: ["perde_resposta"], totalErp: () => 30.01 });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "cria e perde");
  const consultar = s.deps.consultarPedido;
  s.deps.consultarPedido = async (k) => {
    const c = (await consultar(k)) as { pedido_venda_produto: { cabecalho: Record<string, unknown> } };
    delete c.pedido_venda_produto.cabecalho.numero_pedido;
    return c;
  };
  const pid = [...s.docs.values()][0].codigo_pedido;
  const r = await enviarPvPorRecibo(s.deps, {
    recibo: { ...recibo(AB, "30.01"), estado: "despachada", erp_id: pid, erp_numero: "00317" }, payload: payloadDe(AB),
  });
  assertEq([s.confirmacoes[0].p_erp_numero, r.omie_numero_pedido, s.confirmacoes[0].p_prova.numero_fonte], ["00317", "00317", "recibo"], "número conhecido");
  const r2 = await enviarPvPorRecibo(s.deps, {
    recibo: { ...recibo(AB, "30.01"), estado: "despachada", erp_id: pid + 999, erp_numero: "00317" }, payload: payloadDe(AB),
  });
  assert(r2.omie_numero_pedido !== "00317", "número de OUTRO PID não é reaproveitado");
});

Deno.test("classificador de produção: só a chave do PRÓPRIO pedido já cadastrada é duplicata", () => {
  assertEq(ehDuplicidadeDoPedido(new Error("Erro Omie Vendas (oben): Pedido já cadastrado para o Código de Integração [PV_x]")), true, "pedido");
  assertEq(ehDuplicidadeDoPedido(new Error("Item já cadastrado neste pedido")), false, "item");
  assertEq(ehDuplicidadeDoPedido(new Error("Produto já cadastrado")), false, "produto");
  assertEq(ehDuplicidadeDoPedido(new Error("Código de integração do produto não cadastrado")), false, "não cadastrado");
});

Deno.test("PV criado, identidade validada, cor só no obs_item: recibo pendente MAS o ATP ajusta pela consulta", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  const consultar = s.deps.consultarPedido;
  s.deps.consultarPedido = async (k) => {
    const c = (await consultar(k)) as { pedido_venda_produto: { det: Array<Record<string, unknown>> } };
    c.pedido_venda_produto.det[0] = { ...c.pedido_venda_produto.det[0], observacao: { obs_item: "Cor: 10 - AZUL" } };
    return c;
  };
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  const resp = s.confirmacoes[0].p_omie_response as { reconciled?: boolean; payload_origem?: string };
  assertEq([r.veredito_local, resp.reconciled, resp.payload_origem], ["pendente", true, "enviado"], "pendente, reconciled, origem enviado");
});

Deno.test("PV criado e a consulta mostra o MESMO documento CANCELADO: nada confirmado como enviado", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  const consultar = s.deps.consultarPedido;
  s.deps.consultarPedido = async (k) => {
    const c = (await consultar(k)) as { pedido_venda_produto: { infoCadastro: { cancelado: string } } };
    c.pedido_venda_produto.infoCadastro.cancelado = "S";
    return c;
  };
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "CANCELADO", "cancelado lança");
  assertEq([s.confirmacoes.length, s.despachos[0].desfecho], [0, "duplicidade"], "sem confirmação; despacho fecha como documento existente");
});

Deno.test("o número da resposta é o que o BANCO gravou sob o lock do recibo", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  const conf = s.deps.confirmarRecibo;
  s.deps.confirmarRecibo = async (a) => ({ ...(await conf(a)), erp_numero: "00317" });
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  assertEq(r.omie_numero_pedido, "00317", "conf.erp_numero vence o número local");
});
