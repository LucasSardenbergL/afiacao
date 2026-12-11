import {
  bloqueiosDeEnvio, classificarRespostaEnvio, dedupeKeyProposta, hhmmDeTime, hhmmSP, indexarElegibilidade,
  itensDoOrcamento, motivoInelegivel, reservaParaTudo, violacaoInvariantes,
} from "./plano.ts";
import type { CotacaoProposta, LinhaCotada } from "../_shared/wa-proposta-cotacao.ts";

// Roda com: deno test --no-remote supabase/functions/whatsapp-disparo-rota/plano_test.ts (sem dependência remota)
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`assertEquals: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}
/** Exige que lance COM a marca do ramo (não "lançou qualquer coisa"). */
function assertLancaCom(fn: () => unknown, marca: string) {
  try { fn(); } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    if (!msg.includes(marca)) throw new Error(`lançou sem a marca [${marca}]: ${msg}`);
    return;
  }
  throw new Error(`não lançou (esperava [${marca}])`);
}

const linha = (over: Partial<LinhaCotada> = {}): LinhaCotada => ({
  omie_codigo_produto: 1, nome: "LIXA", qtd: 2, preco: 10, fonte: "praticado", estoque: 50, unidade: "UN",
  motivoTrava: null, product_id: "p1", codigo: "L1", descricao: "LIXA 80", ...over,
});
const cotacao = (over: Partial<CotacaoProposta> = {}): CotacaoProposta => ({
  linhas: [linha()], crossSellOk: [], crossSellRemovidos: [], travasGerais: [], travada: false, total: 20, render: "Olá", ...over,
});

Deno.test("dedupe_key é a MESMA do 1-toque (proposta:{cliente}:{rota})", () => {
  assertEquals(dedupeKeyProposta("c1", "2026-12-15"), "proposta:c1:2026-12-15");
});

Deno.test("hhmmSP usa o fuso de SP, não UTC", () => {
  assertEquals(hhmmSP(new Date("2026-12-11T12:05:00Z")), "09:05");
  assertEquals(hhmmSP(new Date("2026-12-11T02:30:00Z")), "23:30");
});

Deno.test("hhmmDeTime: coluna time → HH:MM; ilegível ⇒ null (janela ilegível não abre)", () => {
  assertEquals(hhmmDeTime("07:30:00"), "07:30");
  assertEquals(hhmmDeTime("15:30"), "15:30");
  assertEquals(hhmmDeTime(null), null);
  assertEquals(hhmmDeTime("25:00:00"), null);
});

Deno.test("bloqueios: dormente lista TODOS os motivos; tudo ok ⇒ vazio", () => {
  assertEquals(
    bloqueiosDeEnvio({ modoSimular: true, envioAtivo: false, templateAtivo: false, secretsOk: false, dentroDaJanela: false }),
    ["simulacao_pedida", "chave_desligada", "template_inativo", "sem_secret_d360", "fora_da_janela"],
  );
  assertEquals(bloqueiosDeEnvio({ modoSimular: false, envioAtivo: true, templateAtivo: true, secretsOk: true, dentroDaJanela: true }), []);
});

Deno.test("elegibilidade: precedência opt_out → humano → cadência → compra; limpo ⇒ null", () => {
  const e = { cliente_id: "c", comprou_recente: true, proposta_recente: true, opt_out: true, janela_aberta: true };
  assertEquals(motivoInelegivel(e), "opt_out");
  assertEquals(motivoInelegivel({ ...e, opt_out: false }), "janela_aberta_com_humano");
  assertEquals(motivoInelegivel({ ...e, opt_out: false, janela_aberta: false }), "cadencia_proposta");
  assertEquals(motivoInelegivel({ ...e, opt_out: false, janela_aberta: false, proposta_recente: false }), "comprou_recente");
  assertEquals(motivoInelegivel({ cliente_id: "c", comprou_recente: false, proposta_recente: false, opt_out: false, janela_aberta: false }), null);
});

Deno.test("elegibilidade sem linha para um cliente LANÇA (ausência ≠ elegível)", () => {
  const l = { cliente_id: "a", comprou_recente: false, proposta_recente: false, opt_out: false, janela_aberta: false };
  assertEquals(indexarElegibilidade(["a"], [l]).size, 1);
  assertLancaCom(() => indexarElegibilidade(["a", "b"], [l]), "fail-closed");
});

Deno.test("portão: caps e chave encerram a execução; ja_enviada/fora_do_piloto não", () => {
  for (const r of ["chave_desligada", "template_inativo", "config_ausente", "cap_meta", "cap_dia"]) assertEquals(reservaParaTudo(r), true);
  for (const r of ["ja_enviada", "ja_reservado", "fora_do_piloto"]) assertEquals(reservaParaTudo(r), false);
});

Deno.test("resposta do envio: 200 ok ⇒ enviado com conversationId", () => {
  const d = classificarRespostaEnvio(200, { ok: true, conversationId: "conv1" });
  assertEquals([d.decisao, d.conversationId, d.parar], ["enviado", "conv1", false]);
});

Deno.test("resposta do envio: 2xx fora do contrato e 5xx/502 incerto PARAM (nunca reenvia)", () => {
  assertEquals(classificarRespostaEnvio(200, { ok: false }).decisao, "incerto");
  assertEquals(classificarRespostaEnvio(200, null).parar, true);
  const inc = classificarRespostaEnvio(502, { error: "send_incerto" });
  assertEquals([inc.decisao, inc.parar], ["incerto", true]);
  assertEquals(classificarRespostaEnvio(500, {}).decisao, "incerto");
});

Deno.test("resposta do envio: duplicate pula só o cliente, pelo status do envio existente", () => {
  assertEquals(classificarRespostaEnvio(409, { error: "duplicate", existing: { status: "sent" } }).motivo, "ja_enviada");
  assertEquals(classificarRespostaEnvio(409, { error: "duplicate", existing: { status: "queued" } }).motivo, "envio_em_andamento");
  assertEquals(classificarRespostaEnvio(409, { error: "duplicate", existing: { status: "failed" } }).motivo, "envio_anterior_incerto");
  assertEquals(classificarRespostaEnvio(409, { error: "duplicate" }).parar, false);
});

Deno.test("resposta do envio: opt_out pula; template inativo, teto e recusa do provedor PARAM", () => {
  assertEquals(classificarRespostaEnvio(409, { error: "opt_out" }).decisao, "pulado");
  assertEquals(classificarRespostaEnvio(409, { error: "template inativo (aguardando aprovação Meta?)" }).parar, true);
  assertEquals(classificarRespostaEnvio(429, { error: "teto_diario" }).parar, true);
  const rec = classificarRespostaEnvio(502, { error: "send_failed" });
  assertEquals([rec.decisao, rec.parar], ["falhou", true]);
  assertEquals(classificarRespostaEnvio(400, { error: "x" }).parar, false);
  assertEquals(classificarRespostaEnvio(403, {}).parar, true);
});

Deno.test("invariantes: proposta íntegra passa; travada, total ou preço inválido NÃO", () => {
  assertEquals(violacaoInvariantes(cotacao()), null);
  assertEquals(violacaoInvariantes(cotacao({ travada: true })), "proposta travada");
  assertEquals(violacaoInvariantes(cotacao({ total: 0 })), "total inválido");
  assertEquals(violacaoInvariantes(cotacao({ total: Number.NaN })), "total inválido");
  assertEquals(violacaoInvariantes(cotacao({ linhas: [linha({ preco: null })] })), "preço inválido: LIXA");
  assertEquals(violacaoInvariantes(cotacao({ linhas: [linha({ qtd: 0 })] })), "quantidade inválida: LIXA");
  assertEquals(violacaoInvariantes(cotacao({ linhas: [] })), "cesta vazia");
});

Deno.test("itens do orçamento: payload do 1-toque; linha sem preço ⇒ null (nunca R$ 0)", () => {
  assertEquals(itensDoOrcamento([linha()]), [{
    product_id: "p1", omie_codigo_produto: 1, codigo: "L1", descricao: "LIXA 80", unidade: "UN",
    quantidade: 2, valor_unitario: 10, valor_total: 20,
  }]);
  assertEquals(itensDoOrcamento([linha(), linha({ preco: null })]), null);
  assertEquals(itensDoOrcamento([linha({ preco: Number.NaN })]), null);
});
