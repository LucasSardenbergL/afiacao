// B5 (2.2) — testa o CÓDIGO REAL de `resolverReciboAnterior` (recibo-pv.ts) no runtime real (Deno), com pontas
// simuladas que registram a ORDEM das chamadas: a saída do resolver_antes/contas_mudaram nunca faz IncluirPedido,
// encerra a leitura ANTES do resolver e só pede sem_efeito com ausência AFIRMADA.
// Roda com: deno test --no-remote supabase/functions/omie-vendas-sync/recibo-pv-resolver_test.ts
import type { ReciboEnvio } from "../_shared/recibo-conta.ts";
import { lerPedidoOmie } from "../_shared/recibo-conta.ts";
import {
  type ConsultaPorChave,
  type DepsResolverRecibo,
  type DesfechoPv,
  leituraSemTotalZero,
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
  assertInclui(r.mensagem, "Aguarde 1 minuto", "em voo");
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
  const zero = leituraSemTotalZero(lerPedidoOmie({ pedido_venda_produto: { det, total_pedido: { valor_total_pedido: 0 } } }));
  assertEq([zero.valorCentavos, zero.motivo, zero.linhas?.length], [null, "ConsultarPedido com valor_total_pedido 0", 1], "0 → ausente");
  const semDet = leituraSemTotalZero(lerPedidoOmie({ pedido_venda_produto: { det: [], total_pedido: { valor_total_pedido: 0 } } }));
  assertEq([semDet.valorCentavos, semDet.motivo], [null, "ConsultarPedido sem det[]"], "o motivo anterior é preservado");
  const ok = leituraSemTotalZero(lerPedidoOmie({ pedido_venda_produto: { det, total_pedido: { valor_total_pedido: 20.01 } } }));
  assertEq([ok.valorCentavos, ok.motivo], [2001, null], "total > 0 intacto");
});
