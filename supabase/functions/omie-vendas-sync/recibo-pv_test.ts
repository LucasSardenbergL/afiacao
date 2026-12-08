// Testa o CÓDIGO REAL de recibo-pv.ts no runtime real (Deno), com um ERP SIMULADO que retém o documento por chave
// mesmo quando a resposta se perde. Conta documentos, despachos e confirmações.
// Roda com: deno test --no-remote supabase/functions/omie-vendas-sync/recibo-pv_test.ts
import type { LinhaRecibo, ReciboEnvio } from "../_shared/recibo-conta.ts";
import { erroEscritaAmbigua, OmieEscritaIndeterminada } from "../_shared/omie-chamada-relogio.ts";
import { FaultDefinitivoOmie, faultDefinitivoOmie } from "./edicao-omie.ts";
import {
  avisoEstoqueRecibo,
  avisoParcelaRecibo,
  conferirParcelaRecibo,
  type ConfirmacaoArgs,
  type DepsReciboPv,
  type DepsExclusaoPv,
  ehDuplicidadeDoPedido,
  ehRecusaDefinitivaOmie,
  enviarPvPorRecibo,
  exclusaoComPvAchado,
  provaDeCancelamento,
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

type Modo = "ok" | "perde_resposta" | "rate_limit" | "falha_antes" | "recusa_definitiva" | "rate_limit_e_recusa" | "escrita_ambigua" | "duplicidade_como_fault";
interface Doc { codigo_pedido: number; codigo_cliente: number; det: unknown[]; total: number; cancelado: string }

/** ERP simulado: guarda o documento por chave; `perde_resposta` cria e NÃO devolve. Banco simulado: despachos e
 *  confirmações. */
function simulador(opts: { modos?: Modo[]; confirmarFalha?: Array<null | { code: string; message: string }>; totalErp?: (det: unknown[]) => number } = {}) {
  const modos = [...(opts.modos ?? ["ok"])];
  const falhasConf = [...(opts.confirmarFalha ?? [])];
  const docs = new Map<string, Doc>();
  const despachos: Array<{ id: string; desfecho: string | null }> = [];
  const confirmacoes: ConfirmacaoArgs[] = [];
  // B1a: leituras registradas antes de cada ConsultarPedido e cancelamentos gravados.
  const leituras: Array<{ id: string; desfecho: string | null }> = [];
  const cancelamentos: Array<{ chave: string; erpId: number; prova: Record<string, unknown>; leituraId: string | null }> = [];
  let consultas = 0;
  let http = 0;
  let seqPid = 9000;
  const deps: DepsReciboPv & { falharRegistro?: boolean; falharLeitura?: boolean; falharCancelamento?: boolean } = {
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
      if (modo === "rate_limit" || modo === "rate_limit_e_recusa") {
        http++;                                  // 1ª tentativa recebeu fault de rate-limit (nada criado)
        await antesDeReenviar();
      }
      http++;
      if (modo === "falha_antes") throw new Error("Omie fora do ar (sem resposta)");
      // B6: o Omie RESPONDEU recusando (nada criado) — a classe que o callOmieVendasApi lança para Client-N.
      if (modo === "recusa_definitiva" || modo === "rate_limit_e_recusa") {
        throw new FaultDefinitivoOmie("Erro Omie Vendas (oben): Produto [101] inativo");
      }
      // Transitório ambíguo numa escrita (o Omie PODE ter gravado): a mensagem até cita um Client-N.
      if (modo === "escrita_ambigua") throw erroEscritaAmbigua("IncluirPedido", "oben", "SOAP-ENV:Client-103 Broken response");
      // A duplicidade também chega como fault de resposta recebida: vale a duplicidade (testada antes).
      if (modo === "duplicidade_como_fault" && docs.has(cab.codigo_pedido_integracao)) {
        throw new FaultDefinitivoOmie("Erro Omie Vendas (oben): Pedido já cadastrado para o Código de Integração [PV_x]");
      }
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
    iniciarLeitura: (_r) => {
      if (deps.falharLeitura) return Promise.reject(new Error("iniciar_leitura_recibo falhou (banco fora)"));
      const id = `l${leituras.length + 1}`;
      leituras.push({ id, desfecho: null });
      return Promise.resolve(id);
    },
    concluirLeitura: (id) => {
      const l = leituras.find((x) => x.id === id);
      if (l && l.desfecho === null) l.desfecho = "sem_cancelamento";
      return Promise.resolve();
    },
    registrarCancelamento: (a) => {
      if (deps.falharCancelamento) return Promise.reject(new Error("registrar_cancelamento_observado falhou (banco fora)"));
      cancelamentos.push(a);
      const l = leituras.find((x) => x.id === a.leituraId);
      if (l && l.desfecho === null) l.desfecho = "cancelado";
      return Promise.resolve();
    },
    cancelamentoComprovado: (c) => provaDeCancelamento(c),
    consultarPedido: (chave) => {
      consultas++;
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
      const l = leituras.find((x) => x.id === args.p_prova.leitura_id);
      if (l && l.desfecho === null) l.desfecho = "usada";
      const d = despachos.find((x) => x.id === args.p_despacho_id);
      if (d && d.desfecho === null) d.desfecho = args.p_desfecho;
      return Promise.resolve({ ok: true, estado: (args.p_prova.veredito_local === "pendente" ? "despachada" : args.p_prova.veredito_local) as string, valor_observado: args.p_valor_observado, total_enviado: "30.01" });
    },
    ehDuplicidade: (e) => /já cadastrad/.test(e instanceof Error ? e.message : ""),
    // O REAL da edge (pela classe).
    ehRecusaDefinitiva: ehRecusaDefinitivaOmie,
    // Como o da edge: etapa 80 é cancelado por si só, e marca ≠ 'N' (inclusive ausente) barra.
    cancelado: (c) => {
      const pv = (c as { pedido_venda_produto?: { cabecalho?: { etapa?: string }; infoCadastro?: { cancelado?: string } } })?.pedido_venda_produto;
      return pv?.infoCadastro?.cancelado !== "N" || pv?.cabecalho?.etapa === "80";
    },
    payloadReconciliado: (c) => ({ reconciliado_de: (c as { pedido_venda_produto: { cabecalho: unknown } }).pedido_venda_produto.cabecalho }),
  };
  return { deps, docs, despachos, confirmacoes, leituras, cancelamentos, consultas: () => consultas, http: () => http };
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

// ── B1a: leitura registrada e cancelamento observado ──────────────────────────────────────────────────────────────
/** Consulta do simulador com a marca/etapa trocadas (o documento é o MESMO: PID, chave e cliente conferem). */
function marcar(sim: ReturnType<typeof simulador>, marca: string | undefined, etapa?: string) {
  const consultar = sim.deps.consultarPedido;
  sim.deps.consultarPedido = async (k) => {
    const c = (await consultar(k)) as { pedido_venda_produto: { cabecalho: Record<string, unknown>; infoCadastro: Record<string, unknown> } };
    if (marca === undefined) delete c.pedido_venda_produto.infoCadastro.cancelado;
    else c.pedido_venda_produto.infoCadastro.cancelado = marca;
    if (etapa !== undefined) c.pedido_venda_produto.cabecalho.etapa = etapa;
    return c;
  };
}

Deno.test("B1a: toda confirmação leva a leitura registrada ANTES da consulta (prova.leitura_id) e a usa", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  assertEq([s.leituras.length, s.confirmacoes[0].p_prova.leitura_id, s.leituras[0].desfecho], [1, "l1", "usada"], "1 leitura, usada na confirmação");
});

Deno.test("B1a: falha ao registrar a leitura → nenhuma consulta nem confirmação; o despacho fecha como documento existente", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  s.deps.falharLeitura = true;
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "não consegui registrar a leitura", "sem leitura lança");
  assertEq([s.consultas(), s.confirmacoes.length, s.despachos[0].desfecho], [0, 0, "duplicidade"], "zero consulta, zero confirmação");
  const v = simulador();
  v.deps.falharLeitura = true;
  await lancaCom(() => reconciliarPvPorRecibo(v.deps, { ...recibo(AB, "30.01"), estado: "despachada" }), "iniciar_leitura_recibo falhou", "recuperação sem leitura lança");
  assertEq([v.consultas(), v.despachos.length], [0, 0], "recuperação: nada consultado nem despachado");
});

Deno.test("B1a: cancelado='S' comprovado grava o fato ANTES de lançar — criado, duplicidade e recuperação", async () => {
  // criado + consulta CANCELADA
  const a = simulador({ totalErp: () => 30.01 });
  marcar(a, "S");
  await lancaCom(() => enviarPvPorRecibo(a.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "CANCELADO", "criado cancelado lança");
  assertEq([a.cancelamentos.length, a.cancelamentos[0]?.erpId, a.cancelamentos[0]?.chave, a.leituras[0].desfecho, a.confirmacoes.length],
    [1, 9001, CHAVE, "cancelado", 0], "criado: fato gravado com o PID e a chave");
  // A prova leva a identidade ECOADA (o servidor a confere: CHECK + RPC).
  assertEq([a.cancelamentos[0]?.prova.chave_ecoada, a.cancelamentos[0]?.prova.pid, a.cancelamentos[0]?.prova.cliente],
    [CHAVE, "9001", "1001"], "criado: prova com chave, PID e cliente ecoados");
  // duplicidade + CANCELADO (o documento já existia)
  const b = simulador({ modos: ["perde_resposta", "ok"] });
  await lancaCom(() => enviarPvPorRecibo(b.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "cria e perde");
  b.docs.get(CHAVE)!.cancelado = "S";
  await lancaCom(() => enviarPvPorRecibo(b.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "CANCELADO", "duplicidade cancelada lança");
  assertEq([b.cancelamentos.length, b.cancelamentos[0]?.erpId, b.confirmacoes.length], [1, 9001, 0], "duplicidade: fato gravado");
  // recuperação + etapa 80 (sem a marca)
  const c = simulador({ modos: ["perde_resposta"] });
  await lancaCom(() => enviarPvPorRecibo(c.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "cria e perde");
  marcar(c, "N", "80");
  await lancaCom(() => reconciliarPvPorRecibo(c.deps, { ...recibo(AB, "30.01"), estado: "despachada" }), "CANCELADO", "recuperação cancelada lança");
  assertEq([c.cancelamentos.length, c.cancelamentos[0]?.prova.etapa, c.confirmacoes.length], [1, "80", 0], "recuperação: etapa 80 é prova");
});

Deno.test("B1a: marca AUSENTE barra a confirmação mas não vira fato; a releitura com 'N' confirma", async () => {
  const s = simulador({ modos: ["perde_resposta"], totalErp: () => 30.01 });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "cria e perde");
  const consultar = s.deps.consultarPedido;
  marcar(s, undefined);
  const despachosAntes = s.despachos.length;
  await lancaCom(() => reconciliarPvPorRecibo(s.deps, { ...recibo(AB, "30.01"), estado: "despachada" }), "marca de cancelamento veio ilegível", "ilegível lança");
  assertEq([s.cancelamentos.length, s.leituras[s.leituras.length - 1].desfecho], [0, "sem_cancelamento"], "nada gravado como fato; leitura liberada");
  // Codex r1 do código, P0-4: o documento IDENTIFICADO existe — a recuperação registra isso (despacho 'duplicidade',
  // sem HTTP), senão um EOF anterior levaria o recibo a sem_efeito e o DELETE apagaria a linha com o PV vivo.
  assertEq([s.despachos.length - despachosAntes, s.despachos[s.despachos.length - 1].desfecho, s.http()], [1, "duplicidade", 1],
    "ilegível: prova de documento registrada, nada novo ao Omie");
  s.deps.consultarPedido = consultar;
  const r = await reconciliarPvPorRecibo(s.deps, { ...recibo(AB, "30.01"), estado: "despachada" });
  assertEq(r?.veredito_local, "confirmada", "a releitura com 'N' confirma");
});

Deno.test("B1a: falha ao gravar o cancelamento VISTO → lança mesmo assim e a leitura fica em aberto (barra as outras abas)", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  marcar(s, "S");
  s.deps.falharCancelamento = true;
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "CANCELADO", "lança");
  assertEq([s.confirmacoes.length, s.leituras[0].desfecho], [0, null], "nada confirmado; leitura NÃO encerrada");
});

Deno.test("B1a: confirmação recusada pelo banco → o despacho fecha como documento existente e a leitura se encerra", async () => {
  const s = simulador({ confirmarFalha: [{ code: "23514", message: "CONFIRMAR_RECIBO_EDICAO_EM_CURSO: ha edicao do PV" }], totalErp: () => 30.01 });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "CONFIRMAR_RECIBO_EDICAO_EM_CURSO", "recusa lança com a marca");
  assertEq([s.despachos[0].desfecho, s.leituras[0].desfecho, s.cancelamentos.length], ["duplicidade", "sem_cancelamento", 0], "despacho e leitura encerrados");
});

Deno.test("B1a: provaDeCancelamento — só 'S' exato ou etapa 80; ausente, 'N' e minúsculo são null", () => {
  const c = (marca: unknown, etapa?: string) => ({ pedido_venda_produto: { cabecalho: { etapa }, infoCadastro: marca === undefined ? {} : { cancelado: marca } } });
  assertEq(provaDeCancelamento(c("S", "10")), { cancelado: "S", etapa: "10" }, "S");
  assertEq(provaDeCancelamento(c("N", "80")), { cancelado: "N", etapa: "80" }, "etapa 80");
  assertEq([provaDeCancelamento(c(undefined, "10")), provaDeCancelamento(c("N", "50")), provaDeCancelamento(c("s", "10")), provaDeCancelamento(null)],
    [null, null, null, null], "não provam");
});

Deno.test("B1a (P0-2): cancelamento visto com identidade NÃO ecoada (outra chave, outro cliente, chave ausente) nunca vira fato", async () => {
  // A consulta de PV_A devolve 'S' com o PID, a chave e o cliente de OUTRO documento.
  const outro = simulador({ modos: ["perde_resposta"], totalErp: () => 30.01 });
  await lancaCom(() => enviarPvPorRecibo(outro.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "cria e perde");
  const consultarOrig = outro.deps.consultarPedido;
  const variando = (mut: (cab: Record<string, unknown>) => void) => async (k: string) => {
    const c = (await consultarOrig(k)) as { pedido_venda_produto: { cabecalho: Record<string, unknown>; infoCadastro: Record<string, unknown> } };
    c.pedido_venda_produto.infoCadastro.cancelado = "S";
    mut(c.pedido_venda_produto.cabecalho);
    return c;
  };
  outro.deps.consultarPedido = variando((cab) => { cab.codigo_pedido_integracao = "PV_B"; });
  await lancaCom(() => reconciliarPvPorRecibo(outro.deps, { ...recibo(AB, "30.01"), estado: "despachada" }), "ecoou outra chave", "outra chave lança");
  outro.deps.consultarPedido = variando((cab) => { cab.codigo_cliente = 2002; });
  await lancaCom(() => reconciliarPvPorRecibo(outro.deps, { ...recibo(AB, "30.01"), estado: "despachada" }), "outro cliente", "outro cliente lança");
  // Chave NÃO ecoada (o Omie omitiu): a confirmação já é barrada pelo 'S', mas o fato exige a chave explícita.
  outro.deps.consultarPedido = variando((cab) => { delete cab.codigo_pedido_integracao; });
  await lancaCom(() => reconciliarPvPorRecibo(outro.deps, { ...recibo(AB, "30.01"), estado: "despachada" }), "CANCELADO", "chave ausente lança");
  assertEq([outro.cancelamentos.length, outro.confirmacoes.length], [0, 0], "nenhum fato, nenhuma confirmação");
  // Revisão independente do r2 (P1-a): o 'S' que não virou fato (chave não ecoada) deixa o documento REGISTRADO.
  assertEq(outro.despachos[outro.despachos.length - 1].desfecho, "duplicidade", "chave ausente: documento existente registrado");
});

Deno.test("B1a r2 (P1-a): recuperação vê 'S' e a gravação do fato FALHA → o documento existente fica registrado (sem HTTP)", async () => {
  const s = simulador({ modos: ["perde_resposta"] });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "cria e perde");
  marcar(s, "S");
  s.deps.falharCancelamento = true;
  const antes = s.despachos.length;
  await lancaCom(() => reconciliarPvPorRecibo(s.deps, { ...recibo(AB, "30.01"), estado: "despachada" }), "não ficou registrado", "lança dizendo que não registrou");
  assertEq([s.cancelamentos.length, s.despachos.length - antes, s.despachos[s.despachos.length - 1].desfecho, s.http(), s.confirmacoes.length],
    [0, 1, "duplicidade", 1, 0], "sem fato, mas o documento existe registrado; nada novo ao Omie");
});

// Exclusão sem PID local que ACHOU o PV: o orquestrador real (exclusaoComPvAchado), com banco simulado.
function exclusao(recibos: Array<{ account: string; chave_externa: string; cliente_conta: number; erp_id: number | null }>) {
  const chamadas = { vinculos: 0, cancelamentos: [] as Array<{ chave: string; erpId: number; prova: Record<string, unknown> }> };
  const deps: DepsExclusaoPv & { falharLeitura?: boolean } = {
    recibosDoPedido: () => deps.falharLeitura ? Promise.reject(new Error("leitura do recibo falhou")) : Promise.resolve(recibos),
    vincularLegado: () => { chamadas.vinculos++; return Promise.resolve(null); },
    registrarCancelamento: (a) => { chamadas.cancelamentos.push(a); return Promise.resolve(); },
  };
  return { deps, chamadas };
}
const pvConsulta = (o: { marca?: string; etapa?: string; chave?: string | null; pid?: number; cliente?: number }) => ({
  pedido_venda_produto: {
    cabecalho: {
      codigo_pedido: o.pid ?? 9001, codigo_cliente: o.cliente ?? 1001, etapa: o.etapa ?? "10",
      ...(o.chave === null ? {} : { codigo_pedido_integracao: o.chave ?? CHAVE }),
    },
    infoCadastro: o.marca === undefined ? {} : { cancelado: o.marca },
  },
});
const REC_PED = { account: "oben", chave_externa: CHAVE, cliente_conta: 1001, erp_id: null };

Deno.test("B1a (P0-1): exclusão de pedido SEM recibo = legado de origin/main — vincula e recusa, mesmo com 'S'", async () => {
  for (const marca of ["S", "N", undefined]) {
    const x = exclusao([]);
    await lancaCom(() => exclusaoComPvAchado(x.deps, { account: "oben", chave: CHAVE, codigoPedido: 9001, consulta: pvConsulta({ marca }) }),
      "O vínculo com o app foi recuperado. Cancele o pedido no Omie e depois exclua aqui.", `legado (${marca}) recusa com a mensagem de main`);
    assertEq([x.chamadas.vinculos, x.chamadas.cancelamentos.length], [1, 0], `legado (${marca}): vincula, nada gravado`);
  }
});

Deno.test("B1a (P0-2/P0-3): exclusão COM recibo — 'S' com identidade ecoada apaga; nunca vincula; identidade errada recusa sem gravar", async () => {
  const ok = exclusao([REC_PED]);
  assertEq(await exclusaoComPvAchado(ok.deps, { account: "oben", chave: CHAVE, codigoPedido: 9001, consulta: pvConsulta({ marca: "S" }) }),
    "apagar", "S + identidade → apagar");
  assertEq([ok.chamadas.vinculos, ok.chamadas.cancelamentos.length, ok.chamadas.cancelamentos[0]?.prova.chave_ecoada,
    ok.chamadas.cancelamentos[0]?.prova.pid, ok.chamadas.cancelamentos[0]?.prova.cliente], [0, 1, CHAVE, "9001", "1001"], "fato com identidade");
  // O caso do Codex: PV_A devolve 'S' com PID, chave e cliente de B — e cada desvio isolado.
  for (const [nome, c] of [
    ["chave de B", pvConsulta({ marca: "S", chave: "PV_B" })],
    ["chave não ecoada", pvConsulta({ marca: "S", chave: null })],
    ["outro cliente", pvConsulta({ marca: "S", cliente: 2002 })],
    ["PID de B", pvConsulta({ marca: "S", pid: 9555 })],
  ] as const) {
    const x = exclusao([REC_PED]);
    await lancaCom(() => exclusaoComPvAchado(x.deps, { account: "oben", chave: CHAVE, codigoPedido: 9001, consulta: c }),
      "não confere com o recibo", `${nome} recusa`);
    assertEq([x.chamadas.vinculos, x.chamadas.cancelamentos.length], [0, 0], `${nome}: nada vinculado nem gravado`);
  }
  // Recibo já vinculado a outro PID também não confere.
  const pid = exclusao([{ ...REC_PED, erp_id: 9555 }]);
  await lancaCom(() => exclusaoComPvAchado(pid.deps, { account: "oben", chave: CHAVE, codigoPedido: 9001, consulta: pvConsulta({ marca: "S" }) }),
    "não confere com o recibo", "recibo com outro PID recusa");
  // 'N' e marca ilegível: recusa, sem vincular (a corrida N→S do P0-3 não tem onde escrever) e sem gravar.
  for (const [marca, texto] of [["N", "não está cancelado"], [undefined, "não deu para ler"]] as const) {
    const x = exclusao([REC_PED]);
    await lancaCom(() => exclusaoComPvAchado(x.deps, { account: "oben", chave: CHAVE, codigoPedido: 9001, consulta: pvConsulta({ marca }) }),
      texto, `${marca} recusa`);
    assertEq([x.chamadas.vinculos, x.chamadas.cancelamentos.length], [0, 0], `${marca}: nada vinculado nem gravado`);
  }
  // Leitura do recibo falhou: recusa sem vincular (não se sabe se é legado).
  const f = exclusao([]);
  f.deps.falharLeitura = true;
  await lancaCom(() => exclusaoComPvAchado(f.deps, { account: "oben", chave: CHAVE, codigoPedido: 9001, consulta: pvConsulta({ marca: "N" }) }),
    "leitura do recibo falhou", "leitura falhou recusa");
  assertEq(f.chamadas.vinculos, 0, "leitura falhou: nada vinculado");
});

// ── B1b (P0-3c): valor e linhas vão de forma independente; sem det[] o valor não vai ──────────────────────────────
function comConsultaAlterada(s: ReturnType<typeof simulador>, mexer: (pv: Record<string, unknown>) => void) {
  const orig = s.deps.consultarPedido;
  s.deps.consultarPedido = async (chave) => {
    const c = (await orig(chave)) as { pedido_venda_produto: Record<string, unknown> };
    mexer(c.pedido_venda_produto);
    return c;
  };
}

Deno.test("B1b: linhas ilegíveis com valor legível → o VALOR vai ao banco (total do ERP) e as linhas não", async () => {
  const s = simulador({ totalErp: () => 33.5 });
  comConsultaAlterada(s, (pv) => { pv.det = [{ produto: { codigo_produto: "não-é-código", quantidade: 1, valor_unitario: 1 } }]; });
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  assertEq([r.veredito_local, s.confirmacoes[0].p_valor_observado, s.confirmacoes[0].p_linhas_erp],
    ["pendente", "33.50", null], "pendente, com o valor LIDO e sem linhas");
});

Deno.test("B1b: ConsultarPedido sem det[] → nem valor nem linhas (resposta sem corpo não é prova de total)", async () => {
  const s = simulador({ totalErp: () => 33.5 });
  comConsultaAlterada(s, (pv) => { pv.det = []; });
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  assertEq([r.veredito_local, s.confirmacoes[0].p_valor_observado, s.confirmacoes[0].p_linhas_erp],
    ["pendente", null, null], "pendente sem valor");
});

Deno.test("B1b: linhas legíveis sem valor → as LINHAS vão (antes iam null) e o valor não", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  comConsultaAlterada(s, (pv) => { pv.total_pedido = {}; });
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) });
  assertEq([r.veredito_local, s.confirmacoes[0].p_valor_observado, Array.isArray(s.confirmacoes[0].p_linhas_erp)],
    ["pendente", null, true], "pendente com linhas");
});

Deno.test("B1b: avisoEstoqueRecibo — sem_cobertura e ajuste_falhou viram aviso; vazio = null", () => {
  assertEq(avisoEstoqueRecibo(9001, null), null, "sem write_back");
  assertEq(avisoEstoqueRecibo(9001, { ajuste_falhou: null, sem_cobertura: [] }), null, "nada a dizer");
  const a = avisoEstoqueRecibo(9001, { ajuste_falhou: null, sem_cobertura: [{ sku: 101, tipo: "vencida" }, { tipo: "todas_expiradas" }] });
  assertEq(a !== null && a.includes("PV 9001") && a.includes("1 item(ns) (101)") && a.includes("já tinham expirado"), true, `aviso de cobertura: ${a}`);
  const m = avisoEstoqueRecibo(9001, { ajuste_falhou: null, sem_cobertura: [{ tipo: "medicao_falhou", erro: "XX000: x" }] });
  assertEq(m !== null && m.includes("não foi possível medir") && !m.includes("o saldo não cobria"), true, `falha de medição não vira falta de saldo: ${m}`);
  const e = avisoEstoqueRecibo(9001, { ajuste_falhou: null, sem_cobertura: [{ tipo: "todas_expiradas" }] });
  assertEq(e !== null && e.includes("já tinham expirado") && !e.includes("o saldo não cobria"), true, `todas expiradas não vira falta de saldo: ${e}`);
  const b = avisoEstoqueRecibo(9001, { ajuste_falhou: "40P01: deadlock", sem_cobertura: [] });
  assertEq(b !== null && b.includes("40P01: deadlock"), true, `aviso de ajuste: ${b}`);
});

// ── B1c: avisos de parcela e de previsão no caminho do recibo ──────────────────────────────────────────────
const consultaCom = (cab: Record<string, unknown>) => ({ pedido_venda_produto: { cabecalho: cab } });

Deno.test("B1c: parcela do Omie × condicoes do recibo — igual, divergente, padrão 999 e ausente ≠ valor", () => {
  assertEq(conferirParcelaRecibo({ codigo_parcela: "A30" }, consultaCom({ codigo_parcela: "A30" })).estado, "igual", "mesma parcela");
  assertEq(conferirParcelaRecibo({ codigo_parcela: "A30" }, consultaCom({ codigo_parcela: "000" })),
    { estado: "divergente", recibo: "A30", omie: "000" }, "parcela trocada");
  assertEq(conferirParcelaRecibo({ codigo_parcela: null }, consultaCom({ codigo_parcela: "999" })).estado, "igual",
    "recibo sem parcela = o envio mandou o padrão 999");
  assertEq(conferirParcelaRecibo({ codigo_parcela: null }, consultaCom({ codigo_parcela: "A30" })).estado, "divergente",
    "recibo sem parcela e Omie com outra = divergente (o padrão 999 é o que foi)");
  assertEq(conferirParcelaRecibo({ codigo_parcela: 1 }, consultaCom({ codigo_parcela: "001" })).estado, "igual", "número 1 = \"001\"");
  assertEq(conferirParcelaRecibo({}, consultaCom({ codigo_parcela: "999" })).estado, "nao_conferivel",
    "recibo SEM a chave codigo_parcela não vira 999 (ausente ≠ valor)");
  assertEq(conferirParcelaRecibo({ codigo_parcela: "A30" }, consultaCom({})).estado, "nao_conferivel", "consulta sem a parcela");
  assertEq(conferirParcelaRecibo({ codigo_parcela: "A30" }, consultaCom({ codigo_parcela: "  " })).estado, "nao_conferivel",
    "parcela do Omie em branco é ilegível, nunca 'divergente'");
  assertEq(avisoParcelaRecibo(77, { estado: "nao_conferivel", motivo: "x" }), null, "não conferível não avisa");
  assert(avisoParcelaRecibo(77, { estado: "divergente", recibo: "A30", omie: "000" })?.includes("(000)"), "divergente avisa com a do Omie");
});

Deno.test("B1c: PV com outra parcela → aviso_parcela e a conferência vai na prova; consulta sem parcela não avisa", async () => {
  const s = simulador({ totalErp: () => 30.01 });
  comConsultaAlterada(s, (pv) => { (pv.cabecalho as Record<string, unknown>).codigo_parcela = "000"; });
  const r = await enviarPvPorRecibo(s.deps, { recibo: { ...recibo(AB, "30.01"), condicoes: { codigo_parcela: "A30" } }, payload: payloadDe(AB) });
  assert(r.aviso_parcela?.includes("(000)") && r.aviso_parcela.includes("(A30)"), `aviso_parcela: ${r.aviso_parcela}`);
  assertEq((s.confirmacoes[0].p_prova as Record<string, unknown>).parcela, { estado: "divergente", recibo: "A30", omie: "000" }, "prova.parcela");
  assertEq(r.veredito_local, "confirmada", "a parcela só AVISA: o veredito é de linhas e total");
  const s2 = simulador({ totalErp: () => 30.01 });
  const r2 = await enviarPvPorRecibo(s2.deps, { recibo: { ...recibo(AB, "30.01"), condicoes: { codigo_parcela: "A30" } }, payload: payloadDe(AB) });
  assertEq([r2.aviso_parcela, ((s2.confirmacoes[0].p_prova as Record<string, unknown>).parcela as { estado: string }).estado],
    [null, "nao_conferivel"], "consulta sem codigo_parcela: sem aviso, registrada como não conferível");
});

Deno.test("B1c: PV que JÁ existia com outra previsão de entrega → aviso_previsao; o recém-criado não avisa", async () => {
  const comPrevisao = { ...payloadDe(AB), frete: { previsao_entrega: "10/12/2026" } };
  const s = simulador({ modos: ["perde_resposta", "ok"], totalErp: () => 30.01 });
  comConsultaAlterada(s, (pv) => { pv.frete = { previsao_entrega: "15/12/2026" }; });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: comPrevisao }), "se perdeu", "1ª perde a resposta");
  const r = await enviarPvPorRecibo(s.deps, { recibo: { ...recibo(AB, "30.01"), estado: "despachada" }, payload: comPrevisao });
  assert(r.reconciliado && r.aviso_previsao?.includes("15/12/2026") && r.aviso_previsao.includes("10/12/2026"),
    `aviso_previsao da duplicidade: ${r.aviso_previsao}`);
  const s2 = simulador({ totalErp: () => 30.01 });
  comConsultaAlterada(s2, (pv) => { pv.frete = { previsao_entrega: "15/12/2026" }; });
  const r2 = await enviarPvPorRecibo(s2.deps, { recibo: recibo(AB, "30.01"), payload: comPrevisao });
  assertEq([r2.reconciliado, r2.aviso_previsao], [false, null], "criado agora: a data é a deste envio");
});

// ── B6 P2-1: a recusa definitiva do Omie fecha o despacho como 'recusado'; todo o resto segue transporte ──
Deno.test("B6 P2-1: recusa definitiva (resposta recebida) → despacho 'recusado', nada criado, nada consultado", async () => {
  const s = simulador({ modos: ["recusa_definitiva"] });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "inativo", "a recusa sobe ao vendedor");
  assertEq([s.docs.size, s.despachos.map((d) => d.desfecho), s.consultas(), s.confirmacoes.length], [0, ["recusado"], 0, 0], "recusado");
});

Deno.test("B6 P2-1: rate-limit e depois recusa definitiva → os DOIS despachos fecham como 'recusado'", async () => {
  const s = simulador({ modos: ["rate_limit_e_recusa"] });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "inativo", "recusa");
  assertEq(s.despachos.map((d) => d.desfecho), ["recusado", "recusado"], "cada HTTP com o seu despacho");
});

Deno.test("B6 P2-1 (precisão): NENHUM transitório vira 'recusado' — timeout, rede, escrita ambígua, Error com Client-N no texto", async () => {
  for (const modo of ["perde_resposta", "falha_antes", "escrita_ambigua"] as Modo[]) {
    const s = simulador({ modos: [modo] });
    await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "", modo);
    assertEq(s.despachos.map((d) => d.desfecho), ["erro_transporte"], `${modo} → erro_transporte (o resolver espera o PV tardio)`);
  }
  // O classificador é pela CLASSE: mensagens que citam fault de cliente em Error comum não são recusa.
  const naoRecusas: unknown[] = [
    new Error("Erro Omie Vendas (oben): SOAP-ENV:Client-103 Produto inativo"),
    new Error("OMIE_TRANSIENT (oben): rate limit persistiu após 3 tentativas"),
    new Error("Erro Omie Vendas (oben): HTTP 502"),
    new Error("Erro Omie Vendas (oben): status 5"),
    erroEscritaAmbigua("IncluirPedido", "oben", "SOAP-ENV:Client-103"),
    new DOMException("The signal has been aborted", "AbortError"),
    "SOAP-ENV:Client-103",
    null,
  ];
  for (const e of naoRecusas) assertEq(ehRecusaDefinitivaOmie(e), false, `não é recusa: ${String((e as Error)?.message ?? e)}`);
  assertEq(erroEscritaAmbigua("IncluirPedido", "oben", "x") instanceof OmieEscritaIndeterminada, true, "a ambígua é a escrita indeterminada");
  assertEq(ehRecusaDefinitivaOmie(new FaultDefinitivoOmie("Erro Omie Vendas (oben): Cliente bloqueado")), true, "a classe é recusa");
  // P1 plausível da revisão do B6: Client-N com texto de transitório fora da denylist do callOmieVendasApi.
  for (const texto of ["TIMEOUT no servidor", "Time-out", "Tempo limite excedido", "Tente novamente em instantes", "Serviço indisponível",
    "Falha temporária", "Aguarde 30 segundos", "Servidor sobrecarregado", "service unavailable, try again",
    // B7 (P3-a): o vocabulário de cota do Omie SEM "Aguarde" — redundância, concorrência, bloqueio por consumo.
    "Consumo redundante detectado (REDUNDANT)", "CONSUMO REDUNDANTE", "Já existe uma requisição desse método em andamento",
    "Ja existe uma requisicao desse metodo", "API bloqueada por consumo indevido", "API bloqueada", "Bloqueada por consumo indevido", "consumo indevido da API",
    "Rate limit exceeded", "Too Many Requests",
    // Revisão Fable do B7 (P3-1): NFD, variações de concorrência/bloqueio e o vocabulário de `_shared/omie-falha.ts`.
    "Já existe uma requisição desse método".normalize("NFD"), "Já existe outra requisição deste método", "Existem requisições desse método em curso",
    "A API foi bloqueada", "API está bloqueada por uso indevido", "Bloqueado por uso indevido", "Excesso de requisições",
    "Limite de requisições excedido", "Muitas requisições", "Request throttled", "too many", "Connection timed out", "502 Bad Gateway",
    "REDUNDANT"]) {
    assertEq(ehRecusaDefinitivaOmie(new FaultDefinitivoOmie(`Erro Omie Vendas (oben): ${texto}`)), false, `texto transitório: ${texto}`);
  }
  // B7 (P3-a): "bloquead" só conta ancorado em cota — o cliente/produto bloqueado segue recusa de negócio.
  for (const texto of ["Produto [101] inativo", "Cliente bloqueado para faturamento", "Tag [codigo_parcela] inválida",
    "Cliente bloqueado", "Produto bloqueado para venda", "Pedido duplicado para o cliente", "Consumidor final não informado",
    // Revisão Fable do B7 (P3-2): recusas de negócio que casavam por acidente (alternantes sem \b).
    "Cliente SAPI bloqueado", "Cliente bloqueado por consumo acima do limite de crédito", "Informação redundante no campo X",
    "Produto [CORPORATE LIMITED] inativo", "Cliente [SEPARATE LIMITADA] bloqueado"]) {
    assertEq(ehRecusaDefinitivaOmie(new FaultDefinitivoOmie(`Erro Omie Vendas (oben): ${texto}`)), true, `recusa de negócio: ${texto}`);
  }
  // E quem decide a classe no callOmieVendasApi: só Client-N, e nunca depois de tentativa ambígua.
  assertEq(faultDefinitivoOmie({ faultcode: "SOAP-ENV:Client-103", envioAnteriorAmbiguo: false }), true, "Client-N recebido");
  assertEq(faultDefinitivoOmie({ faultcode: "SOAP-ENV:Client-103", envioAnteriorAmbiguo: true }), false, "depois de ambígua");
  assertEq(faultDefinitivoOmie({ faultcode: "SOAP-ENV:Server", envioAnteriorAmbiguo: false }), false, "Server");
  assertEq(faultDefinitivoOmie({ faultcode: undefined, envioAnteriorAmbiguo: false }), false, "sem faultcode");
});

Deno.test("B6 P2-1: duplicidade que chega como fault de resposta recebida segue duplicidade (testada ANTES da recusa)", async () => {
  const s = simulador({ modos: ["perde_resposta", "duplicidade_como_fault"], totalErp: () => 30.01 });
  await lancaCom(() => enviarPvPorRecibo(s.deps, { recibo: recibo(AB, "30.01"), payload: payloadDe(AB) }), "se perdeu", "1ª perde a resposta");
  const r = await enviarPvPorRecibo(s.deps, { recibo: { ...recibo(AB, "30.01"), estado: "despachada" }, payload: payloadDe(AB) });
  assertEq([s.docs.size, s.despachos.map((d) => d.desfecho), r.reconciliado], [1, ["erro_transporte", "duplicidade"], true], "reconcilia, nunca 'recusado'");
});

Deno.test("B6 P3-1: recibo de total 0 (desconto de 100%) confirma com o 0 lido do ERP", async () => {
  const gratis = [{ ...L("101", 1, 10), desconto: 10 }];
  const s = simulador({ totalErp: () => 0 });
  const r = await enviarPvPorRecibo(s.deps, { recibo: recibo(gratis, "0.00"), payload: payloadDe(gratis) });
  assertEq(s.confirmacoes[0].p_valor_observado, "0.00", "o 0 vai ao banco como leitura válida");
  assertEq(s.confirmacoes[0].p_prova.leitura, "ok", "sem motivo de inconclusiva");
  void r;
});
