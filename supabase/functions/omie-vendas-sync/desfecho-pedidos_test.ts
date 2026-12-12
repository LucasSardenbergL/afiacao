// Roda o CÓDIGO REAL de desfecho-pedidos.ts (sync_pedidos incremental incompleto não vira sucesso).
import {
  concluirSyncPedidosIncremental,
  desfechoSyncPedidosIncremental,
  erroDoCursorPausado,
  MARCA_PEDIDOS_CURSOR_PAUSADO,
  MARCA_PEDIDOS_INCOMPLETO,
  type ResultadoSyncPedidosIncremental,
} from "./desfecho-pedidos.ts";

// Asserções locais em vez de std/assert remoto: `test:edges` roda com `--no-remote`.
function assert(cond: boolean, msg = "assert falhou"): asserts cond {
  if (!cond) throw new Error(msg);
}
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}
function assertStrictEquals(a: unknown, b: unknown) {
  if (a !== b) throw new Error(`assertStrictEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}

function resultado(over: Partial<ResultadoSyncPedidosIncremental>): ResultadoSyncPedidosIncremental {
  return {
    leasePerdido: false, totalSynced: 0, totalItems: 0, totalPaginas: 1,
    lastPage: 0, nextPage: null, complete: true, lastErrorKind: null, ...over,
  };
}

function logFake() {
  const chamadas: Array<{ corpo: Record<string, unknown>; erro: string }> = [];
  return { chamadas, finalizar: (corpo: Record<string, unknown>, erro: string) => { chamadas.push({ corpo, erro }); return Promise.resolve(); } };
}

Deno.test("completo (fim real): 200 com o corpo de sempre e o log NÃO é finalizado aqui", async () => {
  const r = resultado({ totalSynced: 37, lastPage: 2, totalPaginas: 2 });
  const log = logFake();
  const saida = await concluirSyncPedidosIncremental(r, log.finalizar);
  assertStrictEquals(saida.status, 200);
  assertEquals(saida.corpo, { success: true, ...r });
  assertStrictEquals(log.chamadas.length, 0);
});

// O caso de prod: fin_sync_log 81346900-f8ca-459d-8e83-148f804f03c0 (colacor, 2026-10-13 20:20).
Deno.test("transitório esgotado na pág 1: 500, success:false e o log vira erro com a marca", async () => {
  const r = resultado({ complete: false, lastErrorKind: "transient", lastPage: 0, nextPage: 1 });
  const log = logFake();
  const saida = await concluirSyncPedidosIncremental(r, log.finalizar);
  assertStrictEquals(saida.status, 500);
  assertStrictEquals(saida.corpo.success, false);
  assertStrictEquals(saida.corpo.complete, false);
  assertStrictEquals(log.chamadas.length, 1);
  assertStrictEquals(log.chamadas[0].corpo, saida.corpo);
  assert(log.chamadas[0].erro.startsWith(`${MARCA_PEDIDOS_INCOMPLETO}: janela incremental parou na pagina 1 `));
  assert(log.chamadas[0].erro.includes("(motivo: transient); 0 pedido(s) gravado(s)"));
  assertStrictEquals(saida.corpo.error, log.chamadas[0].erro);
});

Deno.test("rate-limit e página anômala também NÃO são sucesso (motivo no texto)", () => {
  for (const kind of ["rate_limit", "http"] as const) {
    const d = desfechoSyncPedidosIncremental(resultado({ complete: false, lastErrorKind: kind, nextPage: 3, totalSynced: 100 }));
    assert(!d.ok, `${kind} virou sucesso`);
    assertStrictEquals(d.status, 500);
    assert(d.erro.includes(`(motivo: ${kind}); 100 pedido(s)`), d.erro);
  }
});

Deno.test("orçamento de páginas esgotado (sem lastErrorKind, sem fim real): 500 com motivo próprio", () => {
  const d = desfechoSyncPedidosIncremental(resultado({ complete: false, lastErrorKind: null, lastPage: 10, nextPage: 11 }));
  assert(!d.ok, "orçamento esgotado virou sucesso");
  assert(d.erro.includes("parou na pagina 11 sem chegar ao fim real do Omie (motivo: orcamento_de_paginas)"), d.erro);
});

// ── Costura no index.ts ───────────────────────────────────────────────────────────────────────
// O handler não é importável no Deno (Deno.serve + supabase-js remoto com `--no-remote`): a ligação
// helper↔handler é conferida no TEXTO. Voltar ao `result = { success: true, ...syncPedidosResult }`
// devolveria 200/'complete' com páginas não lidas sem nenhum teste do helper perceber.
const INDEX = Deno.readTextFileSync(new URL("./index.ts", import.meta.url));
const plano = (s: string) => s.replace(/\s+/g, " ");
function regiao(inicio: string, fim: string): string {
  const i = INDEX.indexOf(inicio);
  assert(i >= 0, `início não achado no index.ts: ${inicio}`);
  const j = INDEX.indexOf(fim, i + inicio.length);
  assert(j > i, `fim não achado no index.ts: ${fim}`);
  return plano(INDEX.slice(i, j));
}
function contem(trecho: string, esperado: string) {
  assert(trecho.includes(plano(esperado)), `costura ausente no index.ts: ${esperado}`);
}

Deno.test("costura: o incremental do sync_pedidos responde o status do desfecho e finaliza o log com o erro", () => {
  const r = regiao("// Modo INCREMENTAL (rolante, sem cursor)", 'case "reparar_orfaos_itens": {');
  contem(r, "const saidaPedidos = await concluirSyncPedidosIncremental(syncPedidosResult, async (corpo, erro) => {");
  contem(r, "await completeVendaSync(supabaseAdmin, vendaLogId, corpo, erro); vendaSyncFinalized = true;");
  contem(r, "if (saidaPedidos.status !== 200) { return new Response(JSON.stringify(saidaPedidos.corpo), { status: saidaPedidos.status,");
  contem(r, "result = saidaPedidos.corpo;");
  assert(!r.includes("success: true"), "o incremental voltou a afirmar success:true por conta própria");
});

// Alerta 792 (04/12/2026): 3 paradas seguidas na pág 4 da Oben gravaram só "motivo: transient" — a
// causa (fault do Omie) morria no console, que o Lovable retém ~10 min. O detalhe agora vai ao log.
Deno.test("incremental parado com lastErrorMessage: o detalhe chega ao error_message E ao results", () => {
  const msg = "pag 4: OMIE_TRANSIENT (oben): erro transitório persistiu após 3 tentativas [omie: SOAP-ERROR: Broken response]";
  const d = desfechoSyncPedidosIncremental(resultado({
    complete: false, lastErrorKind: "transient", lastPage: 3, nextPage: 4, totalSynced: 2, lastErrorMessage: msg,
  }));
  assert(!d.ok, "parada não pode virar sucesso");
  assert(d.erro.includes(`(motivo: transient); 2 pedido(s) gravado(s)`), "texto-base do erro mudou");
  assert(d.erro.endsWith(` — detalhe: ${msg}`), `detalhe ausente do error_message: ${d.erro}`);
  assertStrictEquals(d.corpo.lastErrorMessage, msg);
});

Deno.test("incremental parado SEM lastErrorMessage: error_message igual ao de antes (sem sufixo)", () => {
  const d = desfechoSyncPedidosIncremental(resultado({ complete: false, lastErrorKind: null, lastPage: 3, nextPage: 4 }));
  assert(!d.ok, "parada não pode virar sucesso");
  assert(!d.erro.includes("detalhe:"), `sufixo fabricado sem mensagem: ${d.erro}`);
  assert(d.erro.endsWith("NAO foram importados nesta run"), d.erro);
});

// ── Modo CURSOR (Codex P2, 2026-12-12): pausa por ERRO não pode fechar o fin_sync_log como 'complete' ──
Deno.test("cursor pausado por transitório: erro com a marca, a página e o detalhe", () => {
  const msg = "pag 4: OMIE_TRANSIENT (oben): rate limit";
  const erro = erroDoCursorPausado(resultado({ complete: false, lastErrorKind: "rate_limit", nextPage: 4, totalSynced: 3, lastErrorMessage: msg }));
  assert(erro !== null, "pausa por erro virou sucesso no log");
  assert(erro.startsWith(`${MARCA_PEDIDOS_CURSOR_PAUSADO}: janela pausada na pagina 4 por erro (motivo: rate_limit); 3 pedido(s)`), erro);
  assert(erro.endsWith(` — detalhe: ${msg}`), erro);
});

Deno.test("cursor: completo, só orçamento ou lease perdido NÃO viram erro (controle)", () => {
  assertStrictEquals(erroDoCursorPausado(resultado({ complete: true })), null);
  assertStrictEquals(erroDoCursorPausado(resultado({ complete: false, lastErrorKind: null, nextPage: 9 })), null);
  assertStrictEquals(erroDoCursorPausado(resultado({ complete: false, lastErrorKind: "transient", nextPage: 4, leasePerdido: true })), null);
});

Deno.test("costura: o modo cursor fecha o log como erro quando pausou por erro", () => {
  const r = regiao("const r = await syncPedidos(supabaseAdmin, lease.resumePage", "// Modo INCREMENTAL (rolante, sem cursor)");
  contem(r, "const erroPausa = erroDoCursorPausado({ ...r, leasePerdido: r.leasePerdido || fechamento === \"perdido\" });");
  contem(r, "if (erroPausa) { await completeVendaSync(supabaseAdmin, vendaLogId, corpoCursor, erroPausa); vendaSyncFinalized = true; }");
});
