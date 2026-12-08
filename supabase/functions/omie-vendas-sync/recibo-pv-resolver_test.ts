// B5 (2.2) — testa o CÓDIGO REAL de `resolverReciboAnterior` (recibo-pv.ts) no runtime real (Deno), com pontas
// simuladas que registram a ORDEM das chamadas: a saída do resolver_antes/contas_mudaram nunca faz IncluirPedido,
// encerra a leitura ANTES do resolver e só pede sem_efeito com ausência AFIRMADA.
// Roda com: deno test --no-remote supabase/functions/omie-vendas-sync/recibo-pv-resolver_test.ts
import type { ReciboEnvio } from "../_shared/recibo-conta.ts";
import { lerPedidoOmie } from "../_shared/recibo-conta.ts";
import {
  acaoResolverRecibo,
  type ConsultaPorChave,
  consultaPorChaveClassificada,
  type DepsResolverRecibo,
  type DesfechoPv,
  leituraSemTotalZero,
  type ResolucaoRecibo,
  resolverReciboAnterior,
} from "./recibo-pv.ts";

function assertEq(a: unknown, b: unknown, msg: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`FALHOU: ${msg} — esperado ${jb}, veio ${ja}`);
}
function assertInclui(texto: string | null, trecho: string, msg: string) {
  if (texto === null || !texto.includes(trecho)) throw new Error(`FALHOU: ${msg} — [${texto}] sem [${trecho}]`);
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

function recibo(p: Partial<ReciboEnvio> = {}): ReciboEnvio {
  return {
    id: "rec-1", rascunho_id: "ras-1", account: "oben", seq: 1, estado: "aberta", versao: 3, chave_externa: "PV_so-1",
    sales_order_id: "so-1", os_order_id: null, cliente_conta: 1001, linhas: [], condicoes: {}, marca: "r1:x",
    total_enviado: "30.01", total_completo: true, erp_id: null, titular_user_id: "t", despachos: 0, ...p,
  };
}

function desfecho(estado: string): DesfechoPv {
  return {
    omie_pedido_id: 77, omie_numero_pedido: "00077", estado, veredito_local: "pendente", valor_observado: null,
    total_enviado: "30.01", reconciliado: true, aviso_estoque: null, aviso_previsao: null, aviso_parcela: null,
  };
}

/** Pontas simuladas: `respostas` do resolver por consulta, a consulta pela chave e a reconciliação. */
function pontas(o: {
  resolver?: Record<string, { resultado?: unknown; estado?: unknown }>;
  consulta?: ConsultaPorChave | Error;
  reconciliada?: DesfechoPv | null;
}) {
  const chamadas: string[] = [];
  const deps: DepsResolverRecibo = {
    resolver: (a) => {
      chamadas.push(`resolver:${a.consulta}:v${a.versao}:d${a.despachos}`);
      return Promise.resolve(o.resolver?.[a.consulta] ?? { resultado: "sem_efeito", estado: "sem_efeito" });
    },
    consultarPorChave: (chave) => {
      chamadas.push(`consultar:${chave}`);
      return o.consulta instanceof Error ? Promise.reject(o.consulta) : Promise.resolve(o.consulta ?? { tipo: "ausente" });
    },
    iniciarLeitura: () => {
      chamadas.push("iniciar_leitura");
      return Promise.resolve("lei-1");
    },
    concluirLeitura: (id) => {
      chamadas.push(`concluir_leitura:${id}`);
      return Promise.resolve();
    },
    reconciliar: (_r, lido) => {
      chamadas.push(`reconciliar:${lido.leituraId}`);
      return Promise.resolve(o.reconciliada === undefined ? desfecho("divergente") : o.reconciliada);
    },
  };
  return { deps, chamadas };
}

Deno.test("PV sem despacho: resolver('nao_consultada') → sem_efeito, sem HTTP nem leitura", async () => {
  const { deps, chamadas } = pontas({});
  const r = await resolverReciboAnterior(deps, recibo());
  assertEq(r, { resultado: "sem_efeito", estado: "sem_efeito", mensagem: null }, "destravou");
  assertEq(chamadas, ["resolver:nao_consultada:v3:d0"], "só o resolver");
});

Deno.test("OS sem despacho: resolver('nao_consultada') → sem_efeito, sem HTTP", async () => {
  const { deps, chamadas } = pontas({});
  const r = await resolverReciboAnterior(deps, recibo({ account: "afiacao", sales_order_id: null, chave_externa: "OS_x" }));
  assertEq(r.resultado, "sem_efeito", "destravou");
  assertEq(chamadas, ["resolver:nao_consultada:v3:d0"], "só o resolver");
});

Deno.test("OS com despacho: esta edge não resolve (nem resolver nem HTTP) e diz ao vendedor como sair", async () => {
  const { deps, chamadas } = pontas({});
  const r = await resolverReciboAnterior(deps, recibo({ account: "afiacao", estado: "despachada", despachos: 1, chave_externa: "OS_x" }));
  assertEq([r.resultado, chamadas], ["os_despachada", []], "nenhuma chamada");
  assertInclui(r.mensagem, "Volte o carrinho", "mensagem de saída");
});

Deno.test("PV despachado + ausência AFIRMADA: leitura encerrada ANTES do resolver('ausente_eof')", async () => {
  const { deps, chamadas } = pontas({ consulta: { tipo: "ausente" } });
  const r = await resolverReciboAnterior(deps, recibo({ estado: "despachada", despachos: 2 }));
  assertEq(r.resultado, "sem_efeito", "destravou");
  assertEq(chamadas, ["iniciar_leitura", "consultar:PV_so-1", "concluir_leitura:lei-1", "resolver:ausente_eof:v3:d2"], "ordem");
});

Deno.test("PV despachado + documento ACHADO: a reconciliação do reenvio, sobre a MESMA leitura; nunca o resolver", async () => {
  const { deps, chamadas } = pontas({ consulta: { tipo: "existe", consulta: { cabecalho: { codigo_pedido: 77 } } } });
  const r = await resolverReciboAnterior(deps, recibo({ estado: "despachada", despachos: 1 }));
  assertEq(r, { resultado: "reconciliada", estado: "divergente", mensagem: null }, "terminal: o preparo decide de novo");
  assertEq(chamadas, ["iniciar_leitura", "consultar:PV_so-1", "reconciliar:lei-1"], "sem resolver, sem concluir avulso");
});

Deno.test("documento achado com leitura que não fecha (despachada): avisa para conferir no Omie", async () => {
  const { deps } = pontas({ consulta: { tipo: "existe", consulta: {} }, reconciliada: desfecho("despachada") });
  const r = await resolverReciboAnterior(deps, recibo({ estado: "despachada", despachos: 1 }));
  assertEq(r.resultado, "reconciliada", "reconciliou");
  assertInclui(r.mensagem, "Confira o pedido no Omie", "não destravou");
});

Deno.test("consulta indeterminada: resolver('inconclusiva') (não muda nada) e a mensagem leva o detalhe", async () => {
  const { deps, chamadas } = pontas({
    consulta: { tipo: "indeterminado", detalhe: "OMIE_TRANSIENT 500" },
    resolver: { inconclusiva: { resultado: "consultar", estado: "despachada" } },
  });
  const r = await resolverReciboAnterior(deps, recibo({ estado: "despachada", despachos: 1 }));
  assertEq([r.resultado, r.estado], ["consultar", "despachada"], "pendente");
  assertInclui(r.mensagem, "OMIE_TRANSIENT 500", "detalhe");
  assertInclui(r.mensagem, "nada foi enviado agora", "sem efeito");
  assertEq(chamadas.slice(-2), ["concluir_leitura:lei-1", "resolver:inconclusiva:v3:d1"], "leitura encerrada antes");
});

Deno.test("consulta que LANÇA vira indeterminada (nunca ausência)", async () => {
  const { deps, chamadas } = pontas({ consulta: new Error("timeout"), resolver: { inconclusiva: { resultado: "consultar", estado: "despachada" } } });
  const r = await resolverReciboAnterior(deps, recibo({ estado: "despachada", despachos: 1 }));
  assertEq(r.resultado, "consultar", "pendente");
  assertEq(chamadas.includes("resolver:ausente_eof:v3:d1"), false, "nunca ausente_eof");
});

Deno.test("PV sem despacho com PID local (o banco diz 'consultar'): segue para a consulta pela chave", async () => {
  const { deps, chamadas } = pontas({
    resolver: { nao_consultada: { resultado: "consultar", estado: "aberta" } },
    consulta: { tipo: "existe", consulta: {} }, reconciliada: desfecho("confirmada"),
  });
  const r = await resolverReciboAnterior(deps, recibo());
  assertEq([r.resultado, r.estado], ["reconciliada", "confirmada"], "reconciliou");
  assertEq(chamadas[0], "resolver:nao_consultada:v3:d0", "o banco decide primeiro");
});

Deno.test("despacho em voo: mensagem de aguardar; recibo terminal: nao_aplica sem chamada nenhuma", async () => {
  const a = pontas({ consulta: { tipo: "ausente" }, resolver: { ausente_eof: { resultado: "despacho_em_voo", estado: "despachada" } } });
  const r = await resolverReciboAnterior(a.deps, recibo({ estado: "despachada", despachos: 1 }));
  assertInclui(r.mensagem, "Aguarde alguns minutos", "em voo");
  const b = pontas({});
  const t = await resolverReciboAnterior(b.deps, recibo({ estado: "confirmada" }));
  assertEq([t, b.chamadas], [{ resultado: "nao_aplica", estado: "confirmada", mensagem: null }, []], "terminal");
});

Deno.test("B5 (revisão, P2-a): EOF logo após erro de transporte → aguardar_omie, mensagem de 10 minutos, estado intacto", async () => {
  const a = pontas({ consulta: { tipo: "ausente" }, resolver: { ausente_eof: { resultado: "aguardar_omie", estado: "despachada" } } });
  const r = await resolverReciboAnterior(a.deps, recibo({ estado: "despachada", despachos: 1 }));
  assertEq([r.resultado, r.estado], ["aguardar_omie", "despachada"], "resultado");
  assertInclui(r.mensagem, "Aguarde 10 minutos", "mensagem");
});

Deno.test("resolver sem resposta legível LANÇA (nada mudou); versão ilegível também", async () => {
  const { deps } = pontas({ resolver: { nao_consultada: {} } });
  await lancaCom(() => resolverReciboAnterior(deps, recibo()), "resolver_recibo não respondeu", "resposta vazia");
  await lancaCom(() => resolverReciboAnterior(deps, recibo({ versao: Number.NaN })), "versão/despachos ilegíveis", "NaN");
});

Deno.test("P2-1: total 0 do ConsultarPedido = leitura inconclusiva (as linhas seguem); total > 0 passa intacto", () => {
  const det = [{ produto: { codigo_produto: 101, quantidade: 2, valor_unitario: 10.0026 } }];
  const zero = leituraSemTotalZero(lerPedidoOmie({ pedido_venda_produto: { det, total_pedido: { valor_total_pedido: 0 } } }), "30.01");
  assertEq([zero.valorCentavos, zero.motivo, zero.linhas?.length], [null, "ConsultarPedido com valor_total_pedido 0", 1], "0 → ausente");
  const semDet = leituraSemTotalZero(lerPedidoOmie({ pedido_venda_produto: { det: [], total_pedido: { valor_total_pedido: 0 } } }), "30.01");
  assertEq([semDet.valorCentavos, semDet.motivo], [null, "ConsultarPedido sem det[]"], "o motivo anterior é preservado");
  const ok = leituraSemTotalZero(lerPedidoOmie({ pedido_venda_produto: { det, total_pedido: { valor_total_pedido: 20.01 } } }), "30.01");
  assertEq([ok.valorCentavos, ok.motivo], [2001, null], "total > 0 intacto");
});

Deno.test("B6 P3-1: total 0 do ERP VALE quando o recibo mandou total 0 (desconto de 100%); enviado ilegível descarta", () => {
  const det = [{ produto: { codigo_produto: 101, quantidade: 2, valor_unitario: 10.0026 } }];
  const lido = () => lerPedidoOmie({ pedido_venda_produto: { det, total_pedido: { valor_total_pedido: 0 } } });
  for (const enviado of ["0.00", "0", 0]) {
    const l = leituraSemTotalZero(lido(), enviado);
    assertEq([l.valorCentavos, l.motivo], [0, null], `enviado ${JSON.stringify(enviado)} → o 0 é a leitura certa`);
  }
  for (const enviado of [null, undefined, "", "  ", "abc", "30.01", 0.01]) {
    const l = leituraSemTotalZero(lido(), enviado);
    assertEq(l.valorCentavos, null, `enviado ${JSON.stringify(enviado)} → 0 descartado (inconclusiva)`);
  }
});

// ── B6 P3-2: a classificação da consulta pela chave (antes inline no index.ts) ──
Deno.test("B6 P3-2: consultaPorChaveClassificada — só EOF ou fault do PEDIDO afirmam ausência; o resto é indeterminado", async () => {
  const doc = { pedido_venda_produto: { cabecalho: { codigo_pedido: 777 } } };
  const casos: Array<[string, () => Promise<unknown>, string]> = [
    ["EOF do contrato (null do callOmieVendasApi)", () => Promise.resolve(null), "ausente"],
    ["fault 'Pedido não cadastrado'", () => Promise.reject(new Error("Erro Omie Vendas (oben): Pedido não cadastrado para o Código de Integração [PV_x]")), "ausente"],
    ["documento com codigo_pedido", () => Promise.resolve(doc), "existe"],
    ["timeout", () => Promise.reject(new Error("timeout: a chamada estourou o relógio")), "indeterminado"],
    ["OMIE_TRANSIENT mesmo com 'pedido não encontrado' no texto", () => Promise.reject(new Error("OMIE_TRANSIENT (oben): rate limit persistiu [omie: Pedido não encontrado]")), "indeterminado"],
    ["{} (resposta sem cabeçalho)", () => Promise.resolve({}), "indeterminado"],
    ["codigo_pedido 0", () => Promise.resolve({ pedido_venda_produto: { cabecalho: { codigo_pedido: 0 } } }), "indeterminado"],
    ["codigo_status ≠ 0 (Error comum do callOmieVendasApi)", () => Promise.reject(new Error("Erro Omie Vendas (oben): status 5")), "indeterminado"],
    ["HTTP 500", () => Promise.reject(new Error("Erro Omie Vendas (oben): HTTP 500")), "indeterminado"],
    ["fault de outra entidade (cliente não cadastrado)", () => Promise.reject(new Error("Erro Omie Vendas (oben): Cliente não cadastrado")), "indeterminado"],
    ["lançou não-Error", () => Promise.reject("??"), "indeterminado"],
  ];
  for (const [nome, consultar, esperado] of casos) {
    const c = await consultaPorChaveClassificada(consultar);
    assertEq(c.tipo, esperado, nome);
  }
  const existe = await consultaPorChaveClassificada(() => Promise.resolve(doc));
  assertEq(existe.tipo === "existe" ? existe.consulta : null, doc, "o documento achado segue para a reconciliação");
});

// ── B6 P3-2: o gate do dono da action resolver_recibo (antes inline no index.ts) ──
Deno.test("B6 P3-2: acaoResolverRecibo — só o vendedor do recibo resolve; nada é resolvido antes do gate", async () => {
  const resolvidos: Array<{ id: string; conta: string }> = [];
  const ok: ResolucaoRecibo = { resultado: "sem_efeito", estado: "sem_efeito", mensagem: null };
  const deps = (rec: unknown, erro: { code?: string; message: string } | null = null) => ({
    lerRecibo: (_id: string) => Promise.resolve({ data: rec, error: erro }),
    resolver: (r: ReciboEnvio, conta: "oben" | "colacor") => {
      resolvidos.push({ id: r.id, conta });
      return Promise.resolve(ok);
    },
  });
  const meu = recibo({ vendedor_id: "vend-A" } as Partial<ReciboEnvio>);
  await lancaCom(() => acaoResolverRecibo(deps(meu), { reciboId: "rec-1", userId: "vend-B" }), "é de outro vendedor", "recibo de outro vendedor");
  await lancaCom(() => acaoResolverRecibo(deps(meu), { reciboId: "rec-1", userId: null }), "é de outro vendedor", "sem usuário");
  await lancaCom(() => acaoResolverRecibo(deps(meu), { reciboId: "rec-1", userId: "" }), "é de outro vendedor", "usuário vazio");
  await lancaCom(() => acaoResolverRecibo(deps(recibo()), { reciboId: "rec-1", userId: "vend-A" }), "é de outro vendedor", "recibo sem vendedor_id");
  await lancaCom(() => acaoResolverRecibo(deps(recibo({ vendedor_id: null } as unknown as Partial<ReciboEnvio>)), { reciboId: "rec-1", userId: "vend-A" }), "é de outro vendedor", "vendedor_id null");
  await lancaCom(() => acaoResolverRecibo(deps(meu), { reciboId: "", userId: "vend-A" }), "recibo_id inválido", "recibo_id vazio");
  await lancaCom(() => acaoResolverRecibo(deps(meu), { reciboId: 42, userId: "vend-A" }), "recibo_id inválido", "recibo_id não-string");
  await lancaCom(() => acaoResolverRecibo(deps(null), { reciboId: "rec-1", userId: "vend-A" }), "não encontrado", "recibo ausente");
  await lancaCom(() => acaoResolverRecibo(deps(meu, { code: "42501", message: "negado" }), { reciboId: "rec-1", userId: "vend-A" }), "não consegui ler o recibo", "erro na leitura");
  assertEq(resolvidos.length, 0, "nenhuma recusa chegou ao resolver");
  const r = await acaoResolverRecibo(deps(meu), { reciboId: "rec-1", userId: "vend-A" });
  assertEq([r.success, r.recibo_id, r.resultado, resolvidos], [true, "rec-1", "sem_efeito", [{ id: "rec-1", conta: "oben" }]], "o dono resolve");
  await acaoResolverRecibo(deps(recibo({ vendedor_id: "vend-A", account: "colacor" } as Partial<ReciboEnvio>)), { reciboId: "rec-1", userId: "vend-A" });
  assertEq(resolvidos[1].conta, "colacor", "a conta do Omie é a do RECIBO");
});
