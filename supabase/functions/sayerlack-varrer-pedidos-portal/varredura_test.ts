// `assertEquals` local em vez de std/assert remoto: `test:edges` roda com `--no-remote`.
function assertEquals(atual: unknown, esperado: unknown) {
  const a = JSON.stringify(atual);
  const e = JSON.stringify(esperado);
  if (a !== e) throw new Error(`esperado ${e}, veio ${a}`);
}
import {
  coberturaPendente,
  classificar,
  observacoesDaLista,
  dataBRparaISO,
  inicioDaJanela,
  lerListaConsulta,
  motivoBloqueio,
  aplicarCarencia,
  contratosDoTexto,
  SITUACOES_IMPORTAVEIS,
  portalSayerlackFechado,
  resumoImportacao,
  situacaoCancelada,
  desfechoNoPortal,
  idDoPo,
  janelaDeLeitura,
  marcadorFresco,
  pedidosAReconciliar,
  encerradosSemNf,
  MARGEM_ORFA_DIAS,
  pisoDaOrfa,
  type PedidoDisparadoLido,
  provarLeitura,
  totalAnunciado,
  carenciaTravada,
  reconsultasForaDaJanela,
  type PedidoClassificado,
  desfechoImportacao,
  carenciaRedisparo,
  maisRecente,
  entregaCobertaPeloSync,
} from "./varredura.ts";
import * as leituraOriginal from "../sayerlack-importar-pedido-portal/leitura.ts";
import * as janelaOriginal from "../disparar-pedidos-aprovados/janela-portal.ts";

const linha = (pedido: string, situacao: string, emissao: string, extra: Record<string, string> = {}) => ({
  "Estab": "CAJ", "Pedido": pedido, "Pedido Clien": pedido, "Cliente": "OBEN COMERCIO LTDA", "Situação": situacao,
  "Data Emissão": emissao, "Data Entrega": "26/10/2026", "Vlr Mercadori": "100,0000", "Vlr Total": "106,5000", ...extra,
});

Deno.test("paridade: cópias locais = funções originais das outras edges", () => {
  for (const s of ["26/10/2026", "31/02/2026", "2026-10-26", " 01/01/2020 ", "", "x"]) {
    assertEquals(dataBRparaISO(s), leituraOriginal.dataBRparaISO(s));
  }
  for (const s of ["6 - Cancelado", "Cancelado", "5 - Suspenso", "16 - Outro", "6 -", ""]) {
    assertEquals(situacaoCancelada(s), leituraOriginal.situacaoCancelada(s));
  }
  // Uma semana inteira, de hora em hora (UTC), cobre as bordas sáb 12h e seg 6h de SP.
  const t0 = Date.UTC(2026, 9, 17, 0, 0); // sábado 17/10/2026 00:00 UTC
  for (let h = 0; h < 24 * 7; h++) {
    const d = new Date(t0 + h * 3600_000);
    if (portalSayerlackFechado(d) !== janelaOriginal.portalSayerlackFechado(d)) throw new Error(`diverge em ${d.toISOString()}`);
  }
});

Deno.test("horários do cron: sábado 12:30 SP cai no portal fechado; os outros dias abertos", () => {
  // 15:30 UTC = 12:30 SP · 20:30 UTC = 17:30 SP · 01:30 UTC (dia seguinte) = 22:30 SP.
  assertEquals(portalSayerlackFechado(new Date("2026-10-17T15:30:00Z")), true); // sáb 12:30
  assertEquals(portalSayerlackFechado(new Date("2026-10-16T15:30:00Z")), false); // sex 12:30
  assertEquals(portalSayerlackFechado(new Date("2026-10-17T01:30:00Z")), false); // sex 22:30
  assertEquals(portalSayerlackFechado(new Date("2026-10-19T01:30:00Z")), true); // dom 22:30
  assertEquals(portalSayerlackFechado(new Date("2026-10-19T15:30:00Z")), false); // seg 12:30
});

Deno.test("lista: coluna Pedido EXATA, nº ilegível contado, nº repetido sai (ambíguo)", () => {
  const r = lerListaConsulta([
    linha("2141068", "5 - Suspenso", "15/10/2026"),
    linha("2141070", "1 - Aberto", "16/10/2026", { "Pedido": "", "Pedido Clien": "2141070" }),
    linha("2141071", "1 - Aberto", "16/10/2026"),
    linha("2141071", "1 - Aberto", "16/10/2026"),
  ]);
  assertEquals(r.pedidos, [{ protocolo: "2141068", situacao: "5 - Suspenso", situacao_codigo: "5", emissao: "2026-10-15" }]);
  assertEquals(r.ilegiveis, 1);
  assertEquals(r.repetidos, ["2141071"]);
});

const ctxBase = {
  protocolosNoApp: new Set(["100"]),
  contratosNoOmie: new Set(["200"]),
  situacoesImportaveis: new Set(["1"]),
  emissaoDesde: "2026-10-10",
};

Deno.test("classificação: existente no app/Omie, cancelado, janela, situação fora da lista fechada", () => {
  const { pedidos } = lerListaConsulta([
    linha("100", "1 - Aberto", "15/10/2026"),
    linha("200", "1 - Aberto", "15/10/2026"),
    linha("300", "6 - Cancelado", "15/10/2026"),
    linha("400", "1 - Aberto", "09/10/2026"),
    linha("500", "4 - Faturado", "15/10/2026"),
    linha("600", "Aberto", "15/10/2026"), // sem código: não casa a lista fechada
    linha("700", "1 - Aberto", "15/10/2026"),
    linha("800", "1 - Aberto", "data?"), // emissão ilegível: fora (não presume que é recente)
  ]);
  assertEquals(classificar(pedidos, ctxBase).map((p) => `${p.protocolo}:${p.classe}`), [
    "100:ja_no_app", "200:ja_no_omie", "300:cancelado", "400:fora_da_janela",
    "500:situacao_nao_importavel", "600:situacao_nao_importavel", "700:candidato", "800:fora_da_janela",
  ]);
});

Deno.test("lista fechada VAZIA (estado de partida) = nenhum candidato, só relatório", () => {
  const { pedidos } = lerListaConsulta([linha("700", "1 - Aberto", "15/10/2026")]);
  assertEquals(classificar(pedidos, { ...ctxBase, situacoesImportaveis: new Set() })[0].classe, "situacao_nao_importavel");
});

Deno.test("bloqueio: qualquer pedido em voo/conciliação bloqueia; os demais estados não", () => {
  assertEquals(motivoBloqueio([{ id: 1, status_envio_portal: "sucesso_portal" }, { id: 2, status_envio_portal: null }]), null);
  for (const st of ["enviando_portal", "aceito_portal_sem_protocolo", "indeterminado_requer_conciliacao"]) {
    const m = motivoBloqueio([{ id: 9, status_envio_portal: st }]);
    if (!m || !m.includes(`#9 (${st})`)) throw new Error(`${st} não bloqueou: ${m}`);
  }
});

Deno.test("janela de 7 dias contando hoje, inclusive virada de mês", () => {
  assertEquals(inicioDaJanela("2026-10-16"), "2026-10-10");
  assertEquals(inicioDaJanela("2026-11-03"), "2026-10-28");
});

Deno.test("contrato do Omie: btrim como a RPC, composto 'a/b' conta os dois, lixo some", () => {
  assertEquals(
    [contratosDoTexto(" 2141068 "), contratosDoTexto("1998739/1998740"), contratosDoTexto("AFI26050780"), contratosDoTexto(""), contratosDoTexto(null)],
    [["2141068"], ["1998739", "1998740"], [], [], []],
  );
});

Deno.test("lista do founder: cron importa só 1 Aberto e 5 Suspenso; 2/3 Atendido viram aviso; 4, 6, 7 fora", () => {
  assertEquals([...SITUACOES_IMPORTAVEIS].sort(), ["1", "5"]);
  const { pedidos } = lerListaConsulta([
    linha("801", "1 - Aberto", "15/10/2026"), linha("802", "2 - Atendido Parcial", "15/10/2026"),
    linha("803", "3 - Atendido Total", "15/10/2026"), linha("804", "4 - Pendentes", "15/10/2026"),
    linha("805", "5 - Suspenso", "15/10/2026"), linha("807", "7 - Fatur Balcão", "15/10/2026"),
    linha("100", "3 - Atendido Total", "15/10/2026"), // já no app: não avisa
  ]);
  assertEquals(classificar(pedidos, { ...ctxBase, situacoesImportaveis: SITUACOES_IMPORTAVEIS }).map((p) => `${p.protocolo}:${p.classe}`), [
    "801:candidato", "802:atendido_conferir", "803:atendido_conferir", "804:situacao_nao_importavel",
    "805:candidato", "807:situacao_nao_importavel", "100:ja_no_app",
  ]);
});

Deno.test("resultado da importação: só ok=true com HTTP 2xx é sucesso", () => {
  assertEquals(resumoImportacao(200, { ok: true, mensagem: "x" }).ok, true);
  assertEquals(resumoImportacao(200, { ok: false, mensagem: "Há item sem de-para" }), { ok: false, mensagem: "Há item sem de-para" });
  assertEquals(resumoImportacao(500, { ok: true }).ok, false);
  assertEquals(resumoImportacao(502, "lixo").mensagem, "resposta HTTP 502 sem mensagem");
});

Deno.test("carência: 1ª vista espera; visto antes sem sync complete depois espera; com sync depois (+5 min) importa", () => {
  const { pedidos } = lerListaConsulta([linha("701", "1 - Aberto", "15/10/2026"), linha("702", "1 - Aberto", "15/10/2026"),
    linha("703", "1 - Aberto", "15/10/2026"), linha("704", "1 - Aberto", "15/10/2026")]);
  const cls = classificar(pedidos, { ...ctxBase, situacoesImportaveis: SITUACOES_IMPORTAVEIS });
  const vistos = new Map([["702", "2026-10-16T15:30:00Z"], ["703", "2026-10-16T15:30:00Z"], ["704", "2026-10-16T15:30:00Z"]]);
  // sync terminou 16:15 (> vista + 5 min) para 702/704; para 703 só testamos o caso "sync antes da vista" abaixo.
  assertEquals(aplicarCarencia(cls, vistos, "2026-10-16T16:15:00Z").map((p) => `${p.protocolo}:${p.classe}`),
    ["701:carencia_primeira_vista", "702:candidato", "703:candidato", "704:candidato"]);
  // Sync que terminou só 3 min depois da vista (podia ter começado antes dela) não vale.
  assertEquals(aplicarCarencia(cls, vistos, "2026-10-16T15:33:00Z")[1].classe, "carencia_aguarda_sync");
  // Sem sync complete (marcador ausente / último não-complete) ⇒ espera.
  assertEquals(aplicarCarencia(cls, vistos, null)[1].classe, "carencia_aguarda_sync");
  // Quem não é candidato não muda.
  const outro = classificar(lerListaConsulta([linha("100", "1 - Aberto", "15/10/2026")]).pedidos, ctxBase);
  assertEquals(aplicarCarencia(outro, new Map(), null)[0].classe, "ja_no_app");
});

// ── Reconciliação do PO a reconciliar (v1.3) — o caso real é o pedido 3666 / protocolo 2141466 ──
const MARCADOR = { run_id: "run-172", seq: 172, finalizado_em: "2026-10-28T18:17:04Z" };
function pedido(over: Partial<PedidoDisparadoLido> = {}): PedidoDisparadoLido {
  return {
    id: 3666, status: "disparado", canal_usado: "portal_sayerlack", data_ciclo: "2026-10-16",
    portal_protocolo: "2141466", omie_pedido_compra_id: "12199229881",
    omie_po_inexistente_antes_de: "2026-10-16T22:11:14Z", ...over,
  };
}

Deno.test("a reconciliar: PO fora do run válido entra; visto, sem marcador, outro status/canal ou PO ilegível ficam fora", () => {
  assertEquals(pedidosAReconciliar([pedido()], MARCADOR, new Set()).map((p) => p.pedido_id), [3666]);
  assertEquals(pedidosAReconciliar([pedido()], MARCADOR, new Set(["12199229881"])), []);
  assertEquals(pedidosAReconciliar([pedido()], null, new Set()), []);
  assertEquals(pedidosAReconciliar([pedido({ status: "concluido_recebido" })], MARCADOR, new Set()), []);
  assertEquals(pedidosAReconciliar([pedido({ canal_usado: "email" })], MARCADOR, new Set()), []);
  assertEquals(pedidosAReconciliar([pedido({ omie_pedido_compra_id: "PO-1294" })], MARCADOR, new Set()), []);
  assertEquals(pedidosAReconciliar([pedido({ omie_pedido_compra_id: null })], MARCADOR, new Set()), []);
  assertEquals(pedidosAReconciliar([pedido({ portal_protocolo: null })], MARCADOR, new Set()), []);
});

Deno.test("a reconciliar: guard causal — PO criado DEPOIS do run não teve chance de ser visto", () => {
  assertEquals(pedidosAReconciliar([pedido({ omie_po_inexistente_antes_de: "2026-10-28T19:00:00Z" })], MARCADOR, new Set()), []);
  assertEquals(pedidosAReconciliar([pedido({ omie_po_inexistente_antes_de: "lixo" })], MARCADOR, new Set()), []);
  assertEquals(pedidosAReconciliar([pedido({ omie_po_inexistente_antes_de: null })], MARCADOR, new Set()).length, 1);
});

Deno.test("janela: estende até 1 dia antes do ciclo mais antigo; além do teto de 30 dias fica fora do alcance", () => {
  const [a] = pedidosAReconciliar([pedido()], MARCADOR, new Set());
  const j = janelaDeLeitura("2026-10-28", [a]);
  assertEquals(j.emissaoDesde, "2026-10-15");
  assertEquals(j.alcancaveis.length, 1);
  assertEquals(janelaDeLeitura("2026-10-28", []).emissaoDesde, inicioDaJanela("2026-10-28"));
  const velho = { ...a, data_ciclo: "2026-09-20" };
  const jv = janelaDeLeitura("2026-10-28", [velho]);
  assertEquals([jv.emissaoDesde, jv.alcancaveis.length, jv.foraDoAlcance.length], [inicioDaJanela("2026-10-28"), 0, 1]);
});

Deno.test("desfecho: só situação 6 EXATA num protocolo único encerra; o resto só relata", () => {
  const [a] = pedidosAReconciliar([pedido()], MARCADOR, new Set());
  const listado = (situacao: string, codigo: string | null) => ({ protocolo: "2141466", situacao, situacao_codigo: codigo, emissao: "2026-10-16" });
  const classe = (pedidos: ReturnType<typeof listado>[], repetidos: string[] = []) => desfechoNoPortal([a], { pedidos, repetidos })[0].classe;
  assertEquals(classe([listado("6 - Cancelado", "6")]), "cancelado_no_portal");
  assertEquals(classe([listado("1 - Aberto", "1")]), "vivo_ou_outro");
  assertEquals(classe([listado("3 - Atendido Total", "3")]), "vivo_ou_outro");
  // texto "Cancelado" sem o código fechado NÃO encerra (situação renomeada/ilegível não decide).
  assertEquals(classe([listado("Cancelado", null)]), "vivo_ou_outro");
  assertEquals(classe([]), "nao_encontrado");
  assertEquals(classe([listado("6 - Cancelado", "6")], ["2141466"]), "protocolo_repetido");
  assertEquals(classe([listado("6 - Cancelado", "6"), listado("1 - Aberto", "1")]), "protocolo_repetido");
});

Deno.test("identidade do PO: forma canônica de bigint (zeros à esquerda caem), fora da faixa segura = ilegível", () => {
  assertEquals(idDoPo("00101"), "101");
  assertEquals(idDoPo(12199229881), "12199229881");
  assertEquals(idDoPo("9007199254740993"), null); // > MAX_SAFE_INTEGER: o number do PostgREST já viria arredondado
  assertEquals(idDoPo("0"), null);
  assertEquals(idDoPo(" 12 "), "12");
  // Visto como "101" no run ⇒ o pedido com "00101" está PRESENTE (Codex P1: antes entrava como ausente).
  assertEquals(pedidosAReconciliar([pedido({ omie_pedido_compra_id: "00101" })], MARCADOR, new Set(["101"])), []);
});

Deno.test("marcador: só autoriza encerrar até 26 h do fim do run válido", () => {
  const fim = Date.parse(MARCADOR.finalizado_em);
  assertEquals(marcadorFresco(MARCADOR, fim + 26 * 3600_000), true);
  assertEquals(marcadorFresco(MARCADOR, fim + 26 * 3600_000 + 1), false);
  assertEquals(marcadorFresco({ ...MARCADOR, finalizado_em: "lixo" }, fim), false);
});

// ── Onda 3 (2026-11-07): rodada nunca verde sem prova ──
const HEADERS = ["Pedido", "Pedido Cliente", "Situação", "Data Emissão", "Vlr Mercadoria", "Vlr Total"];
// `respostaDoClique: true` = o script prendeu o total à consulta do NOSSO clique (v1.13); sem isso nada prova.
const base = { headers: HEADERS, ilegiveis: 0, repetidos: [] as string[], respostaDoClique: true as unknown };
// 0 linhas só vale com prova POSITIVA de tudo: `success: true`, o nosso filtro no pedido e a repetição igual.
const ZERO_DE_NOVO = { linhas: 0, total: 0, sucesso: true, filtro: true };
const zeroProvado = { ...base, linhasLidas: 0, respostaTotal: 0 as unknown, respostaSucesso: true as unknown, filtroNoPedido: true as unknown, zeroRepetido: ZERO_DE_NOVO as unknown };

Deno.test("prova: 0 linhas SEM total anunciado é erro (incidente 23/10 e 03/11: 0 lidos e sucesso)", () => {
  const r = provarLeitura({ ...base, linhasLidas: 0 });
  assertEquals(r.ok ? "ok" : r.motivo, "zero_lidos_sem_prova");
});
Deno.test("prova: 0 linhas COM o portal dizendo 0 de 0 — e dizendo de novo na consulta repetida — é sucesso", () => {
  assertEquals(provarLeitura(zeroProvado), { ok: true, total: 0 });
  assertEquals(provarLeitura({ ...zeroProvado, respostaTotal: undefined, info: "Mostrando 0 até 0 de 0 registros", zeroRepetido: { ...ZERO_DE_NOVO, total: "0" } }), { ok: true, total: 0 });
});

// ── v1.13 (2026-11-17): o "0 de 0" de outra consulta não é prova ──
// Incidente: 4 rodadas das 22:30 (09, 12, 13 e 16/11) gravaram prova_leitura='ok' com 0 linhas; o total (0) era de
// uma consulta que a própria página do portal tinha feito, não da nossa.
Deno.test("prova: total que não está preso ao NOSSO clique não prova nada — com 0 linhas ou com o total batendo", () => {
  for (const vinculo of [undefined, null, false, "true", 1]) {
    const zero = provarLeitura({ ...zeroProvado, respostaDoClique: vinculo });
    assertEquals(zero.ok ? "ok" : zero.motivo, "resposta_sem_vinculo");
    const cheia = provarLeitura({ ...base, respostaDoClique: vinculo, linhasLidas: 9, respostaTotal: 9 });
    assertEquals(cheia.ok ? "ok" : cheia.motivo, "resposta_sem_vinculo");
  }
  // Controle: o mesmo, com o vínculo, prova.
  assertEquals(provarLeitura({ ...base, linhasLidas: 9, respostaTotal: 9 }), { ok: true, total: 9 });
});
Deno.test("prova: pedido do clique que SABIDAMENTE levava outro filtro não prova — com qualquer contagem (Codex P0)", () => {
  const cheia = provarLeitura({ ...base, linhasLidas: 9, respostaTotal: 9, filtroNoPedido: false });
  assertEquals(cheia.ok ? "ok" : cheia.motivo, "resposta_sem_vinculo");
  assertEquals(!cheia.ok && cheia.detalhe.includes("não levava o nosso filtro"), true);
  const zero = provarLeitura({ ...zeroProvado, filtroNoPedido: false });
  assertEquals(zero.ok ? "ok" : zero.motivo, "resposta_sem_vinculo");
  // Com linhas, "não deu para saber" (null: o portal pode não expor o filtro no pedido) não reprova sozinho.
  assertEquals(provarLeitura({ ...base, linhasLidas: 9, respostaTotal: 9, filtroNoPedido: null }), { ok: true, total: 9 });
});
Deno.test("prova: 0 linhas sem confirmar que o pedido levava o nosso filtro é erro (não deu para saber ≠ levava)", () => {
  for (const filtro of [undefined, null, "true", 1]) {
    const r = provarLeitura({ ...zeroProvado, filtroNoPedido: filtro });
    assertEquals(r.ok ? "ok" : r.motivo, "zero_lidos_sem_prova");
  }
});
Deno.test("prova: um único 0 de 0 não basta — sem a consulta repetida (ou com ela ilegível) é erro", () => {
  for (const repetido of [undefined, null, "0", { linhas: null, total: null }, { ...ZERO_DE_NOVO, total: null }, { linhas: 0, sucesso: true, filtro: true }, { total: 0, sucesso: true, filtro: true }, { ...ZERO_DE_NOVO, linhas: -1 }]) {
    const r = provarLeitura({ ...zeroProvado, zeroRepetido: repetido });
    assertEquals(r.ok ? "ok" : r.motivo, "zero_lidos_sem_prova");
  }
});
Deno.test("prova: a repetição só confirma se ELA também for leitura boa — erro do portal ou outro filtro nela não confirmam (Codex P0)", () => {
  for (const repetido of [
    { ...ZERO_DE_NOVO, sucesso: false }, // 1ª vazia por tropeço, 2ª respondendo o envelope de erro com a lista zerada
    { ...ZERO_DE_NOVO, sucesso: null }, { ...ZERO_DE_NOVO, sucesso: "true" }, { linhas: 0, total: 0, filtro: true },
    { ...ZERO_DE_NOVO, filtro: false }, { ...ZERO_DE_NOVO, filtro: null }, { linhas: 0, total: 0, sucesso: true },
  ]) {
    const r = provarLeitura({ ...zeroProvado, zeroRepetido: repetido });
    assertEquals(r.ok ? "ok" : r.motivo, "zero_lidos_sem_prova");
  }
});
Deno.test("prova: 0 linhas e a MESMA consulta repetida trazendo linha é zero_nao_confirmado", () => {
  for (const repetido of [{ ...ZERO_DE_NOVO, linhas: 8, total: 8 }, { ...ZERO_DE_NOVO, total: 8 }, { linhas: 8, total: null }, { ...ZERO_DE_NOVO, linhas: "3" }]) {
    const r = provarLeitura({ ...zeroProvado, zeroRepetido: repetido });
    assertEquals(r.ok ? "ok" : r.motivo, "zero_nao_confirmado");
  }
});
Deno.test("prova: 0 linhas só com success === true do portal — false, ausente, texto ou número não afirmam sucesso", () => {
  for (const sucesso of [false, undefined, null, "false", "true", 0, 1]) {
    const r = provarLeitura({ ...zeroProvado, respostaSucesso: sucesso });
    assertEquals(r.ok ? "ok" : r.motivo, "zero_lidos_sem_prova");
  }
  const erro = provarLeitura({ ...zeroProvado, respostaSucesso: false });
  assertEquals(!erro.ok && erro.detalhe.includes("success=false"), true);
  // Com linhas lidas e total batendo, o campo não reprova sozinho (a linha lida é a evidência; o valor vai ao registro).
  assertEquals(provarLeitura({ ...base, linhasLidas: 3, respostaTotal: 3, respostaSucesso: false }), { ok: true, total: 3 });
});
Deno.test("prova: lidos tem de ser o total anunciado (página perdida ⇒ erro)", () => {
  const r = provarLeitura({ ...base, linhasLidas: 10, respostaTotal: 23 });
  assertEquals(r.ok ? "ok" : r.motivo, "lidos_diferente_do_total");
  assertEquals(provarLeitura({ ...base, linhasLidas: 23, respostaTotal: "23" }), { ok: true, total: 23 });
});
Deno.test("prova: com linhas e sem total também é erro (não prova lista inteira)", () => {
  const r = provarLeitura({ ...base, linhasLidas: 22 });
  assertEquals(r.ok ? "ok" : r.motivo, "total_nao_anunciado");
});
Deno.test("prova: coluna obrigatória ausente (DOM mudou) é erro antes de tudo", () => {
  const r = provarLeitura({ ...base, headers: ["Pedido Cliente", "Situação", "Data Emissão", "Vlr Total"], linhasLidas: 3, respostaTotal: 3 });
  assertEquals(r.ok ? "ok" : r.motivo, "colunas_ausentes");
  // "Pedido Cliente" NÃO conta como "Pedido" (exato).
  assertEquals(!r.ok && r.detalhe.startsWith("colunas ausentes na consulta: Pedido"), true);
});
Deno.test("prova: linha ilegível e protocolo repetido são erro, não descarte silencioso", () => {
  const a = provarLeitura({ ...base, linhasLidas: 3, respostaTotal: 3, ilegiveis: 1 });
  assertEquals(a.ok ? "ok" : a.motivo, "linhas_ilegiveis");
  const b = provarLeitura({ ...base, linhasLidas: 3, respostaTotal: 3, repetidos: ["2140603"] });
  assertEquals(b.ok ? "ok" : b.motivo, "protocolo_repetido");
});
Deno.test("total anunciado: JSON do DataTables vence; texto pt/en; lixo é null", () => {
  assertEquals(totalAnunciado({ respostaTotal: 7, info: "de 7 registros" }), 7);
  assertEquals(totalAnunciado({ info: "Mostrando de 1 até 10 de 1.234 registros" }), 1234);
  assertEquals(totalAnunciado({ info: "Showing 1 to 10 of 23 entries" }), 23);
  assertEquals(totalAnunciado({ respostaTotal: -1 }), null);
  assertEquals(totalAnunciado({ respostaTotal: 2.5 }), null);
  assertEquals(totalAnunciado({ info: "Processando..." }), null);
  assertEquals(totalAnunciado({}), null);
});
Deno.test("carência presa: só aguarda_sync com 1ª vista há mais de 6 h", () => {
  const agora = Date.parse("2026-11-07T12:00:00Z");
  const cl = [
    { protocolo: "1", classe: "carencia_aguarda_sync" },
    { protocolo: "2", classe: "carencia_aguarda_sync" },
    { protocolo: "3", classe: "candidato" },
  ] as unknown as PedidoClassificado[];
  const vistos = new Map([["1", "2026-11-07T05:00:00Z"], ["2", "2026-11-07T07:00:00Z"], ["3", "2026-11-01T00:00:00Z"]]);
  assertEquals(carenciaTravada(cl, vistos, agora).map((t) => t.protocolo), ["1"]);
});
Deno.test("reconsultas além da janela: tentativa mais antiga primeiro (nunca tentado na frente); sem os já lidos; teto", () => {
  const r = reconsultasForaDaJanela({
    lidos: new Set(["111"]),
    semPoNoApp: [{ protocolo: "111", pedido_id: 1 }, { protocolo: "222", pedido_id: 2, ultima_tentativa: "2026-11-05T00:00:00Z" }, { protocolo: "555", pedido_id: 5 }],
    falhasAbertas: [{ protocolo: "444", ultima_em: "2026-11-01T00:00:00Z" }, { protocolo: "333", ultima_em: "2026-11-06T00:00:00Z" }, { protocolo: "222", ultima_em: "2026-10-01" }, { protocolo: "x", ultima_em: "2026-01-01" }],
    teto: 3,
  });
  assertEquals(r.map((q) => q.protocolo + ":" + q.origem), ["555:app_sem_po", "444:falha_aberta", "222:app_sem_po"]);
  assertEquals(reconsultasForaDaJanela({ lidos: new Set(), semPoNoApp: [], falhasAbertas: [] }), []);
});
Deno.test("reconsultas: 13 pendências persistentes — com a tentativa gravada, a 13ª entra em ≤ 4 rodadas (Codex P2)", () => {
  let falhas = Array.from({ length: 13 }, (_, i) => ({ protocolo: String(9000000 + i), ultima_em: `2026-10-${String(10 + i).padStart(2, "0")}T00:00:00Z` }));
  const tentados = new Set<string>();
  for (let rodada = 0; rodada < 4; rodada++) {
    const fila = reconsultasForaDaJanela({ lidos: new Set(), semPoNoApp: [], falhasAbertas: falhas });
    for (const q of fila) tentados.add(q.protocolo);
    falhas = falhas.map((f) => fila.some((q) => q.protocolo === f.protocolo) ? { ...f, ultima_em: `2026-11-0${rodada + 1}T00:00:00Z` } : f);
  }
  assertEquals(tentados.size, 13);
});
Deno.test("total: recordsFiltered + DataTables + texto; divergência é explícita", () => {
  assertEquals(totalAnunciado({ respostaTotal: 7, dtTotal: 7, info: "de 7 registros" }), 7);
  assertEquals(totalAnunciado({ dtTotal: 5 }), 5);
  assertEquals(totalAnunciado({ respostaTotal: 7, dtTotal: 9 }), "divergente");
  const r = provarLeitura({ ...base, linhasLidas: 7, respostaTotal: 7, dtTotal: 9 });
  assertEquals(r.ok ? "ok" : r.motivo, "total_divergente");
});

// ── Onda 5A: situação do portal gravada no pedido ──
Deno.test("observacoesDaLista: só pedido do app com código 1..7", () => {
  const { pedidos } = lerListaConsulta([
    { "Pedido": "2141001", "Situação": "6 - Cancelado", "Data Emissão": "01/11/2026", "Vlr": "1,00" },
    { "Pedido": "2141002", "Situação": "1 - Aberto", "Data Emissão": "01/11/2026", "Vlr": "1,00" },
    { "Pedido": "2141003", "Situação": "Cancelado", "Data Emissão": "01/11/2026", "Vlr": "1,00" },
    { "Pedido": "2141004", "Situação": "12 - Novo", "Data Emissão": "01/11/2026", "Vlr": "1,00" },
    { "Pedido": "2141005", "Situação": "6 - Cancelado", "Data Emissão": "01/11/2026", "Vlr": "1,00" },
  ]);
  assertEquals(
    observacoesDaLista(pedidos, new Set(["2141001", "2141002", "2141003", "2141004"])),
    [{ protocolo: "2141001", codigo: "6", texto: "6 - Cancelado" }, { protocolo: "2141002", codigo: "1", texto: "1 - Aberto" }],
  );
  // leitura imperfeita (outra linha ilegível/repetida): só o 6 bloqueia, nada libera
  assertEquals(
    observacoesDaLista(pedidos, new Set(["2141001", "2141002"]), { soCancelados: true }),
    [{ protocolo: "2141001", codigo: "6", texto: "6 - Cancelado" }],
  );
});

// ── Revisão 2 (2026-11-08) ──
const CAB = ["Estab", "Pedido", "Pedido Clien", "Cliente", "Situação", "Data Emissão", "Data Entrega", "Vlr Mercadori", "Vlr Total"];

Deno.test("B1: situação/data ilegíveis são PRODUZIDAS como ilegíveis pela leitura da lista e reprovam a prova", () => {
  // As linhas cruas, como o navegador devolve: a contagem sai de lerListaConsulta, não é injetada.
  const linhas = [
    linha("2141100", "1 - Aberto", "16/10/2026"),
    linha("2141101", "", "16/10/2026"),            // situação vazia (antes: situacao_nao_importavel, prova ok)
    linha("2141102", "1 - Aberto", "??"),          // emissão ilegível (antes: fora_da_janela, prova ok)
    linha("2141103", "Suspenso", "31/02/2026"),     // as duas ilegíveis na MESMA linha: conta 1
    linha("2141104", "8 - Novo", "16/10/2026"),     // código fora do select real
  ];
  const lista = lerListaConsulta(linhas);
  assertEquals(lista.ilegiveis, 4);
  assertEquals(lista.ilegiveis_detalhe.map((d) => `${d.protocolo}:${d.campo}`),
    ["2141101:situacao", "2141102:emissao", "2141103:situacao", "2141103:emissao", "2141104:situacao"]);
  // O pedido de nº legível segue na lista, sem código (nunca candidato, nunca observação de situação).
  assertEquals(lista.pedidos.map((p) => `${p.protocolo}:${p.situacao_codigo}`), ["2141100:1", "2141101:null", "2141102:1", "2141103:null", "2141104:null"]);
  const prova = provarLeitura({ headers: CAB, linhasLidas: linhas.length, respostaTotal: linhas.length, ilegiveis: lista.ilegiveis, repetidos: lista.repetidos, respostaDoClique: true });
  assertEquals(prova.ok ? "ok" : prova.motivo, "linhas_ilegiveis");
  // E a lista toda legível prova ok (controle: a reprovação acima é DA ilegibilidade).
  const boa = lerListaConsulta([linhas[0]]);
  const provaBoa = provarLeitura({ headers: CAB, linhasLidas: 1, respostaTotal: 1, ilegiveis: boa.ilegiveis, repetidos: boa.repetidos, respostaDoClique: true });
  assertEquals(provaBoa.ok ? "ok" : provaBoa.motivo, "ok");
});

Deno.test("B6/B7: desfecho da importadora — só o CONTRATO dela (ok booleano + mensagem) é resposta", () => {
  assertEquals(desfechoImportacao(200, { ok: true, mensagem: "importado" }), "ok");
  assertEquals(desfechoImportacao(200, { ok: false, mensagem: "IP002" }), "falha");
  assertEquals(desfechoImportacao(500, { ok: false, etapa: "importacao", mensagem: "erro" }), "falha");
  // Sem contrato: indeterminado (o pedido pode ter entrado).
  assertEquals(desfechoImportacao(0, { ok: false, mensagem: "rede" }), "indeterminado");
  assertEquals(desfechoImportacao(200, {}), "indeterminado");
  assertEquals(desfechoImportacao(504, { msg: "gateway timeout" }), "indeterminado");
  assertEquals(desfechoImportacao(200, { ok: "true", mensagem: "x" }), "indeterminado");
  assertEquals(desfechoImportacao(200, { ok: true }), "indeterminado");
  assertEquals(desfechoImportacao(200, "texto"), "indeterminado");
  assertEquals(desfechoImportacao(200, null), "indeterminado");
  assertEquals(desfechoImportacao(200, [{ ok: true, mensagem: "x" }]), "indeterminado");
  // ok:true em HTTP de erro não é sucesso.
  assertEquals(desfechoImportacao(500, { ok: true, mensagem: "x" }), "falha");
});

Deno.test("B3: situação lida e NÃO gravada pela importadora vai junto da mensagem da pendência", () => {
  const r = resumoImportacao(200, { ok: false, motivo: "pedido_cancelado", situacao_gravada: "erro", mensagem: "cancelado" });
  assertEquals(r.mensagem.includes("NÃO foi gravada"), true);
  assertEquals(resumoImportacao(200, { ok: false, situacao_gravada: "aceita", mensagem: "cancelado" }).mensagem, "cancelado");
});

Deno.test("B5: carência do re-disparo — sync complete depois da última mudança + 5 min", () => {
  const agora = Date.parse("2026-11-09T15:00:00Z");
  assertEquals(carenciaRedisparo("2026-11-09T12:00:00Z", "2026-11-09T12:06:00Z", agora), "pode");
  assertEquals(carenciaRedisparo("2026-11-09T12:00:00Z", "2026-11-09T12:04:59Z", agora), "aguarda_sync");
  assertEquals(carenciaRedisparo("2026-11-09T12:00:00Z", null, agora), "aguarda_sync");
  assertEquals(carenciaRedisparo("2026-11-09T08:00:00Z", "2026-11-09T07:00:00Z", agora), "aguarda_sync_travado");
  assertEquals(carenciaRedisparo(null, "2026-11-09T14:00:00Z", agora), "aguarda_sync_travado");
  assertEquals(maisRecente("2026-11-09T12:00:00Z", "2026-11-09T13:00:00Z"), "2026-11-09T13:00:00.000Z");
  assertEquals(maisRecente(null, "2026-11-09T13:00:00Z"), "2026-11-09T13:00:00.000Z");
  assertEquals(maisRecente(null, undefined), null);
});

Deno.test("B7 (Codex rev. 2): a importadora que declara desfecho indeterminado nunca vira falha reconhecida", () => {
  assertEquals(desfechoImportacao(200, { ok: false, etapa: "importacao", desfecho: "indeterminado", mensagem: "não sei" }), "indeterminado");
  assertEquals(desfechoImportacao(500, { ok: false, etapa: "importacao", desfecho: "indeterminado", mensagem: "não sei" }), "indeterminado");
});

Deno.test("B5 (Codex rev. 2): re-disparo só com a entrega dentro da janela que o sync cobre (−50..+110 d)", () => {
  const hoje = "2026-11-09";
  assertEquals(entregaCobertaPeloSync("2026-11-20", hoje), true);
  assertEquals(entregaCobertaPeloSync("2026-09-20", hoje), true);   // −50
  assertEquals(entregaCobertaPeloSync("2026-09-19", hoje), false);  // −51
  assertEquals(entregaCobertaPeloSync("2027-02-27", hoje), true);   // +110
  assertEquals(entregaCobertaPeloSync("2027-02-28", hoje), false);  // +111
  assertEquals(entregaCobertaPeloSync(null, hoje), false);
  assertEquals(entregaCobertaPeloSync("lixo", hoje), false);
});

Deno.test("cobertura: só relê quem não tem leitura do protocolo desde o início do dia; emissão mais antiga − 3 dias", () => {
  const inicio = "2026-11-09T00:00:00-03:00";
  const r = coberturaPendente([
    { pedido_id: 1, protocolo: "2145852", enviado_em: "2026-10-29", observado_ate: null },
    { pedido_id: 2, protocolo: "2146313", enviado_em: "2026-11-03", observado_ate: "2026-11-06T20:35:00Z" },
    { pedido_id: 3, protocolo: "2147222", enviado_em: "2026-11-05", observado_ate: "2026-11-09T15:35:00Z" },
  ], inicio, "2026-11-09");
  assertEquals(r.pendentes.map((p) => p.pedido_id), [1, 2]);
  assertEquals(r.emissaoDesde, "2026-10-26");
  assertEquals(r.foraDoAlcance, []);
});

Deno.test("cobertura: nada pendente ⇒ sem leitura; além de 90 dias ⇒ fora do alcance (o vigia cobra); sem data ⇒ o teto", () => {
  const inicio = "2026-11-09T00:00:00-03:00";
  assertEquals(coberturaPendente([{ pedido_id: 3, protocolo: "1", enviado_em: "2026-11-05", observado_ate: "2026-11-09T03:00:01Z" }], inicio, "2026-11-09").emissaoDesde, null);
  const velho = coberturaPendente([{ pedido_id: 4, protocolo: "2", enviado_em: "2026-07-01", observado_ate: null }], inicio, "2026-11-09");
  assertEquals([velho.pendentes.length, velho.foraDoAlcance.length, velho.emissaoDesde], [0, 1, null]);
  const semData = coberturaPendente([{ pedido_id: 5, protocolo: "3", enviado_em: null, observado_ate: "lixo" }], inicio, "2026-11-09");
  assertEquals([semData.pendentes.length, semData.emissaoDesde], [1, "2026-08-12"]);
  // leitura ANTES do início do dia (23:59 de ontem em SP) não vale para hoje
  assertEquals(coberturaPendente([{ pedido_id: 6, protocolo: "4", enviado_em: "2026-11-05", observado_ate: "2026-11-09T02:59:00Z" }], inicio, "2026-11-09").pendentes.length, 1);
});

// ── PO ENCERRADO no Omie sem NF (pedido 4557 / protocolo 2152582 / PO 12215604475, watchdog 825, 2026-12-08) ──
const AGORA_ENC = Date.parse("2026-12-08T12:00:00Z");
const PUB_OK = { status: "publicado", habilitado: true, publicado_em: "2026-12-08T02:18:49Z" };
function espelho(over: Record<string, unknown> = {}) {
  return {
    omie_codigo_pedido: 12215604475, fornecedor_codigo_omie: 2400000123, t1_data_pedido: "2026-11-20T17:06:00Z",
    encerrado_omie_em: "2026-12-08T02:18:49Z",
    t2_data_faturamento: null, t4_data_recebimento: null, nfe_numero: null, ...over,
  } as Parameters<typeof encerradosSemNf>[1][number];
}

Deno.test("encerrados sem NF: só com publicação publicada+habilitada+fresca e PO sem NF/faturamento/recebimento", () => {
  assertEquals([...encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC)], ["12215604475"]);
  // publicação ausente, não publicada, desabilitada, velha (>26 h), do futuro ou sem data ⇒ nada
  assertEquals(encerradosSemNf(null, [espelho()], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf({ ...PUB_OK, status: "coletando" }, [espelho()], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf({ ...PUB_OK, habilitado: false }, [espelho()], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf({ ...PUB_OK, habilitado: null }, [espelho()], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf({ ...PUB_OK, publicado_em: "2026-12-07T09:00:00Z" }, [espelho()], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf({ ...PUB_OK, publicado_em: "2026-12-09T00:00:00Z" }, [espelho()], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf({ ...PUB_OK, publicado_em: null }, [espelho()], AGORA_ENC).size, 0);
  // encerrado DEPOIS de faturar/receber/ter NF é compra concluída ⇒ fora; não encerrado ⇒ fora
  assertEquals(encerradosSemNf(PUB_OK, [espelho({ t2_data_faturamento: "2026-12-01T00:00:00Z" })], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf(PUB_OK, [espelho({ t4_data_recebimento: "2026-12-03T00:00:00Z" })], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf(PUB_OK, [espelho({ nfe_numero: "88123" })], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf(PUB_OK, [espelho({ nfe_numero: "  " })], AGORA_ENC).size, 1);
  assertEquals(encerradosSemNf(PUB_OK, [espelho({ encerrado_omie_em: null })], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf(PUB_OK, [espelho({ omie_codigo_pedido: "abc" })], AGORA_ENC).size, 0);
  // borda exata de 26 h: no limite entra, 1 ms depois sai
  const pub26 = new Date(AGORA_ENC - 26 * 3600_000).toISOString();
  assertEquals(encerradosSemNf({ ...PUB_OK, publicado_em: pub26 }, [espelho()], AGORA_ENC).size, 1);
  assertEquals(encerradosSemNf({ ...PUB_OK, publicado_em: pub26 }, [espelho()], AGORA_ENC + 1).size, 0);
});

Deno.test("encerrados sem NF (v1.16): NF ÓRFÃ do mesmo fornecedor a partir do pedido barra; sem fornecedor/data barra", () => {
  const orfa = (over: Record<string, unknown> = {}) => ({
    fornecedor_codigo_omie: 2400000123, t2_data_faturamento: "2026-11-25T00:00:00Z", t4_data_recebimento: null, ...over,
  } as NonNullable<Parameters<typeof encerradosSemNf>[3]>[number]);
  // órfã do mesmo fornecedor depois do pedido (por faturamento ou por recebimento) ⇒ fora
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa()]).size, 0);
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC,
    [orfa({ t2_data_faturamento: "2026-11-01T00:00:00Z", t4_data_recebimento: "2026-11-21T00:00:00Z" })]).size, 0);
  // fornecedor igual mas em formato string ⇒ casa igual
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ fornecedor_codigo_omie: " 2400000123 " })]).size, 0);
  // órfã sem data nenhuma ou com data ilegível ⇒ não dá para descartar ⇒ fora
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ t2_data_faturamento: null })]).size, 0);
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ t2_data_faturamento: "lixo" })]).size, 0);
  // v1.17 (Fable P1): pedido 20/11 14:06 SP; a NF do MESMO dia (emissão 00:00 SP) e a de poucos dias antes barram
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ t2_data_faturamento: "2026-11-20T00:00:00-03:00" })]).size, 0);
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ t2_data_faturamento: "2026-11-19T00:00:00Z" })]).size, 0);
  // piso = 00:00 SP de 13/11 (20/11 − 7 dias): no piso barra, 1 ms antes não barra
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ t2_data_faturamento: "2026-11-13T00:00:00-03:00" })]).size, 0);
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ t2_data_faturamento: "2026-11-13T02:59:59.999Z" })]).size, 1);
  // órfã ANTERIOR à margem do pedido, ou de OUTRO fornecedor, ou sem fornecedor ⇒ não barra
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ t2_data_faturamento: "2026-11-12T00:00:00-03:00" })]).size, 1);
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ fornecedor_codigo_omie: 999 })]).size, 1);
  assertEquals(encerradosSemNf(PUB_OK, [espelho()], AGORA_ENC, [orfa({ fornecedor_codigo_omie: null })]).size, 1);
  // PO sem fornecedor ou sem data do pedido ⇒ não há como descartar órfã ⇒ fora
  assertEquals(encerradosSemNf(PUB_OK, [espelho({ fornecedor_codigo_omie: null })], AGORA_ENC).size, 0);
  assertEquals(encerradosSemNf(PUB_OK, [espelho({ t1_data_pedido: null })], AGORA_ENC).size, 0);
});

Deno.test("pisoDaOrfa (v1.17): 00:00 SP do dia do pedido menos a margem, para qualquer hora do dia", () => {
  const piso1311 = Date.parse("2026-11-13T00:00:00-03:00");
  assertEquals(MARGEM_ORFA_DIAS, 7);
  assertEquals(pisoDaOrfa(Date.parse("2026-11-20T14:06:00-03:00")), piso1311);
  assertEquals(pisoDaOrfa(Date.parse("2026-11-20T00:00:00-03:00")), piso1311);
  assertEquals(pisoDaOrfa(Date.parse("2026-11-20T23:59:59.999-03:00")), piso1311);
  // 23:30 SP do dia 19 ainda é dia 19 em SP, mesmo já sendo dia 20 em UTC
  assertEquals(pisoDaOrfa(Date.parse("2026-11-19T23:30:00-03:00")), Date.parse("2026-11-12T00:00:00-03:00"));
});

Deno.test("a reconciliar: PO ainda VISTO pelo detector mas encerrado sem NF entra com via encerrado_sem_nf", () => {
  const p = pedido({ id: 4557, portal_protocolo: "2152582", omie_pedido_compra_id: "12215604475",
    omie_po_inexistente_antes_de: "2026-11-20T17:05:59Z" });
  const vistos = new Set(["12215604475"]);
  // sem o conjunto de encerrados: visto ⇒ fora (o comportamento que deixava o incidente aberto)
  assertEquals(pedidosAReconciliar([p], MARCADOR, vistos), []);
  const PROVA = { seq: 261, publicado_em: "2026-12-08T02:18:49Z" };
  assertEquals(pedidosAReconciliar([p], MARCADOR, vistos, new Set(["12215604475"]), PROVA),
    [{ pedido_id: 4557, protocolo: "2152582", omie_po_id: "12215604475", data_ciclo: "2026-10-16", via: "encerrado_sem_nf",
      publicacao: PROVA }]);
  // v1.16: sem a prova da publicação (seq + publicado_em) o caminho novo não age
  assertEquals(pedidosAReconciliar([p], MARCADOR, vistos, new Set(["12215604475"])), []);
  // os outros filtros continuam valendo para o encerrado
  assertEquals(pedidosAReconciliar([{ ...p, status: "concluido_recebido" }], MARCADOR, vistos, new Set(["12215604475"]), PROVA), []);
  assertEquals(pedidosAReconciliar([{ ...p, canal_usado: "email" }], MARCADOR, vistos, new Set(["12215604475"]), PROVA), []);
  assertEquals(pedidosAReconciliar([p], null, vistos, new Set(["12215604475"]), PROVA), []);
  // ausente do run segue sem via (o caminho antigo não muda)
  assertEquals(pedidosAReconciliar([pedido()], MARCADOR, new Set())[0].via, undefined);
});
