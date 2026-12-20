// Roda com: deno test --no-remote supabase/functions/picking-fila-omie/coleta_test.ts
import {
  type Acompanhada,
  AUSENCIAS_PARA_SAIR_DA_JANELA,
  codigoOmie,
  comRetryConcorrente,
  ESPERAS_CONCORRENTE_MS,
  conferirFiltro,
  ordemDosCodigos,
  paginasDaCauda,
  janelaDaListagem,
  montarLoteSync,
  canceladoNoOmie,
  dataOmieParaIso,
  faultDeFimDePagina,
  montarLote,
  normalizarPedido,
  type Pagina,
  paginar,
  quantidadeTexto,
  resumirLeitura,
} from "./coleta.ts";
import { classificarFaultCota } from "../_shared/omie-cota.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(msg ?? `assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}

function ped(codigo: number | string | null, dInc = "05/10/2026", det: unknown[] = [item(1)]) {
  return {
    cabecalho: { codigo_pedido: codigo, numero_pedido: `N${codigo}` },
    infoCadastro: { dInc, dAlt: "06/10/2026", hAlt: "10:00:00" },
    det,
  };
}

function item(ci: number, extra: Record<string, unknown> = {}) {
  return {
    ide: { codigo_item: ci },
    produto: { codigo_produto: 900 + ci, codigo: `P${ci}`, descricao: "Lixa", quantidade: 2, unidade: "UN", ean: "789", ...extra },
  };
}

function pagina(total: number, pedidos: unknown[]): Pagina {
  return { tipo: "corpo", corpo: { total_de_registros: total, pedido_venda_produto: pedidos } };
}

/** Lister de mentira: devolve as páginas em ordem e conta as chamadas. */
function lister(paginas: Pagina[]) {
  const chamadas: number[] = [];
  return {
    chamadas,
    listar: (n: number) => {
      chamadas.push(n);
      return Promise.resolve(paginas[n - 1] ?? { tipo: "corpo", corpo: { total_de_registros: 0, pedido_venda_produto: [] } } as Pagina);
    },
  };
}

Deno.test("codigoOmie: inteiro positivo seguro ou texto de dígitos; o resto é null", () => {
  assertEquals([codigoOmie(12), codigoOmie("0012"), codigoOmie("12"), codigoOmie(0), codigoOmie(1.5), codigoOmie(null)], [
    "12",
    null,
    "12",
    null,
    null,
    null,
  ]);
  assertEquals(codigoOmie(2 ** 60), null, "acima do inteiro seguro do JS não é aceito (perderia dígitos)");
});

Deno.test("quantidadeTexto: número vira texto sem arredondar; ausente é null, nunca 0", () => {
  assertEquals([quantidadeTexto(2), quantidadeTexto(1.25), quantidadeTexto("3.5"), quantidadeTexto(null)], ["2", "1.25", "3.5", null]);
  assertEquals(quantidadeTexto(1e-7), "1e-7", "notação científica passa como veio — o banco recusa (bloqueado_dado)");
});

Deno.test("dataOmieParaIso: dd/mm/aaaa válida; data impossível ou fora do formato = null", () => {
  assertEquals([dataOmieParaIso("05/10/2026"), dataOmieParaIso("31/02/2026"), dataOmieParaIso("2026-10-05"), dataOmieParaIso("")], [
    "2026-10-05",
    null,
    null,
    null,
  ]);
});

Deno.test("normalizarPedido: monta o formato da RPC; item malformado passa com null para o banco decidir", () => {
  const n = normalizarPedido(ped(77, "05/10/2026", [item(1), { ide: {}, produto: { quantidade: null } }]));
  assertEquals(n?.codigo_pedido, "77");
  assertEquals(n?.cliente_nome, null, "a listagem não traz nome do cliente");
  assertEquals(n?.itens[0], { codigo_item: "1", codigo_produto: "901", codigo: "P1", descricao: "Lixa", quantidade: "2", unidade: "UN", ean: "789" });
  assertEquals(n?.itens[1], { codigo_item: null, codigo_produto: null, codigo: null, descricao: null, quantidade: null, unidade: null, ean: null });
  assertEquals(normalizarPedido(ped(null)), null, "sem codigo_pedido não há pedido");
});

Deno.test("faultDeFimDePagina: 'Não existem registros' é fim; REDUNDANT não", () => {
  assertEquals(faultDeFimDePagina("ERROR: Não existem registros para a página [3]!"), true);
  assertEquals(faultDeFimDePagina("Consumo redundante detectado. Aguarde 5 segundos (REDUNDANT)"), false);
});

Deno.test("paginar: vai até a página vazia (não confia em total_de_paginas) e fica completa", async () => {
  const l = lister([pagina(3, [ped(1), ped(2)]), pagina(3, [ped(3)])]);
  const r = await paginar(l.listar, { tetoPaginas: 10 });
  if (!r.ok) throw new Error(r.erro);
  assertEquals(l.chamadas, [1, 2, 3], "a 3ª chamada é a página vazia que prova o fim");
  assertEquals([r.listagem.presentes, r.listagem.total_de_registros, r.listagem.completa], [["1", "2", "3"], 3, true]);
});

Deno.test("paginar: o 'não existem registros' encerra como página vazia", async () => {
  const l = lister([pagina(1, [ped(1)]), { tipo: "fim" }]);
  const r = await paginar(l.listar, { tetoPaginas: 10 });
  if (!r.ok) throw new Error(r.erro);
  assertEquals([r.listagem.paginas, r.listagem.completa], [2, true]);
});

Deno.test("paginar: página mutável — pedido empurrado para a página seguinte se repete → incompleta", async () => {
  // Entrou um pedido novo na frente entre a página 1 e a 2: o último da 1 reaparece na 2 e o total muda.
  const l = lister([pagina(3, [ped(1), ped(2)]), pagina(4, [ped(2), ped(3)])]);
  const r = await paginar(l.listar, { tetoPaginas: 10 });
  if (!r.ok) throw new Error(r.erro);
  assertEquals(r.listagem.completa, false);
  assertEquals(r.listagem.motivos_incompleta, ["codigo_repetido_entre_paginas", "total_de_registros_mudou_entre_paginas"]);
  assertEquals(r.listagem.presentes, ["1", "2", "2", "3"], "a repetição vai ao banco — ele recusa a completude sozinho");
});

Deno.test("paginar: página mutável — um pedido saiu e o total bate por coincidência → a repetição denuncia", async () => {
  // Total estável em 3, mas o pedido 9 saiu e o 2 deslizou: 1,2 | 2,3 — 4 lidos para total 3.
  const l = lister([pagina(3, [ped(1), ped(2)]), pagina(3, [ped(2), ped(3)])]);
  const r = await paginar(l.listar, { tetoPaginas: 10 });
  if (!r.ok) throw new Error(r.erro);
  assertEquals(r.listagem.motivos_incompleta, ["codigo_repetido_entre_paginas", "presentes_diferente_do_total"]);
});

Deno.test("paginar: página mutável — um pedido deslizou para trás e sumiu da leitura → total denuncia", async () => {
  const l = lister([pagina(4, [ped(1), ped(2)]), pagina(4, [ped(4)])]);
  const r = await paginar(l.listar, { tetoPaginas: 10 });
  if (!r.ok) throw new Error(r.erro);
  assertEquals(r.listagem.motivos_incompleta, ["presentes_diferente_do_total"]);
});

Deno.test("paginar: erro numa página (REDUNDANT, timeout) aborta a coleta inteira — nada parcial", async () => {
  const l = lister([pagina(4, [ped(1), ped(2)]), { tipo: "erro", erro: "Consumo redundante detectado (REDUNDANT)" }]);
  const r = await paginar(l.listar, { tetoPaginas: 10 });
  assertEquals(r.ok, false);
  if (r.ok) return;
  assertEquals(r.erro, "página 2: Consumo redundante detectado (REDUNDANT)");
  assertEquals(l.chamadas, [1, 2], "não re-tenta nem segue para a página 3");
});

Deno.test("paginar: resposta atrasada não muda a ordem — a página seguinte só sai depois da anterior", async () => {
  const ordem: string[] = [];
  const r = await paginar(async (n) => {
    ordem.push(`ini${n}`);
    if (n === 1) await new Promise((res) => setTimeout(res, 20));
    ordem.push(`fim${n}`);
    return n === 1 ? pagina(1, [ped(1)]) : { tipo: "fim" };
  }, { tetoPaginas: 5, entrePaginas: () => Promise.resolve(void ordem.push("tregua")) });
  assertEquals(r.ok, true);
  assertEquals(ordem, ["ini1", "fim1", "tregua", "ini2", "fim2"]);
});

Deno.test("paginar: teto de páginas sem página vazia é erro, não listagem", async () => {
  // Sem fim; da página 20 em diante dá erro, para o teste FALHAR (e não pendurar) se o teto sumir.
  const sempre = (n: number): Promise<Pagina> =>
    Promise.resolve(n < 20 ? pagina(999, [ped(n)]) : { tipo: "erro", erro: "passou do teto" });
  const r = await paginar(sempre, { tetoPaginas: 3 });
  assertEquals([r.ok, r.ok ? null : r.erro], [false, "teto de 3 páginas atingido sem página vazia"]);
});

Deno.test("paginar: registro sem codigo_pedido ou página sem total → incompleta", async () => {
  const a = await paginar(lister([pagina(2, [ped(1), ped(null)])]).listar, { tetoPaginas: 5 });
  if (!a.ok) throw new Error(a.erro);
  assertEquals(a.listagem.motivos_incompleta, ["presentes_diferente_do_total", "registro_sem_codigo_pedido"]);
  const b = await paginar(lister([{ tipo: "corpo", corpo: { pedido_venda_produto: [ped(1)] } }]).listar, { tetoPaginas: 5 });
  if (!b.ok) throw new Error(b.erro);
  assertEquals(b.listagem.motivos_incompleta, ["pagina_sem_total_de_registros", "sem_total_de_registros"]);
});

Deno.test("paginar: filtro vazio legítimo — 'não existem registros' ou página vazia com total 0 na 1ª — é completo com total 0", async () => {
  const a = await paginar(lister([{ tipo: "fim" }]).listar, { tetoPaginas: 5 });
  if (!a.ok) throw new Error(a.erro);
  assertEquals([a.listagem.total_de_registros, a.listagem.completa, a.listagem.paginas], [0, true, 1]);
  const b = await paginar(lister([pagina(0, [])]).listar, { tetoPaginas: 5 });
  if (!b.ok) throw new Error(b.erro);
  assertEquals([b.listagem.total_de_registros, b.listagem.completa], [0, true]);
});

Deno.test("paginar: 1ª página vazia SEM total, ou vazia com total > 0, não é vazio validado", async () => {
  const a = await paginar(lister([{ tipo: "corpo", corpo: {} }]).listar, { tetoPaginas: 5 });
  if (!a.ok) throw new Error(a.erro);
  assertEquals([a.listagem.completa, a.listagem.motivos_incompleta], [false, ["pagina_sem_total_de_registros", "sem_total_de_registros"]]);
  const b = await paginar(lister([pagina(7, [])]).listar, { tetoPaginas: 5 });
  if (!b.ok) throw new Error(b.erro);
  assertEquals(b.listagem.motivos_incompleta, ["presentes_diferente_do_total"]);
});

Deno.test("montarLote: corte decide a admissão; acompanhado presente entra mesmo fora do corte; dInc ausente não admite", () => {
  const regs = [ped(10, "11/09/2026"), ped(11, "10/09/2026"), ped(12, "10/09/2026"), ped(13, ""), ped(14, "01/01/2020")];
  const lote = montarLote(regs, "2026-09-11", new Set(["12", "14"]));
  assertEquals(lote.pedidos.map((p) => p.codigo_pedido), ["10", "12", "14"]);
  assertEquals([lote.admitidos_pelo_corte, lote.acompanhados_presentes, lote.fora_do_corte, lote.sem_data_inclusao], [1, 2, 2, 1]);
});

Deno.test("montarLote: repetido entre páginas sai uma vez só (o banco recusa duplicata em p_pedidos)", () => {
  const lote = montarLote([ped(5, "01/10/2026", [item(1)]), ped(5, "01/10/2026", [item(1), item(2)])], "2026-09-01", new Set());
  assertEquals(lote.pedidos.length, 1);
  assertEquals(lote.pedidos[0].itens.length, 2, "fica a leitura mais recente");
});

Deno.test("montarLote: ordena por código numérico, não lexicográfico", () => {
  const lote = montarLote([ped(100), ped(20), ped(3)], "2026-01-01", new Set());
  assertEquals(lote.pedidos.map((p) => p.codigo_pedido), ["3", "20", "100"]);
});

Deno.test("resumirLeitura: conta itens ilegíveis e o dInc anterior ao corte que o filtro deixou passar", () => {
  const listagem = {
    registros: [ped(1, "01/10/2026", [item(1), item(2, { ean: null, unidade: "" })]), ped(2, "15/08/2026"), ped(3, "02/10/2026", [])],
    presentes: ["1", "2", "3"],
    total_de_registros: 3,
    paginas: 2,
    completa: true,
    motivos_incompleta: [],
  };
  const r = resumirLeitura(listagem, "2026-09-11");
  assertEquals([r.admitidos_pelo_corte, r.fora_do_corte, r.dinc_antes_do_corte, r.dinc_mais_antigo], [2, 1, 1, "2026-08-15"]);
  assertEquals([r.linhas, r.linhas_sem_unidade, r.linhas_com_ean, r.pedidos_sem_itens], [2, 1, 1, 1]);
});

Deno.test("conferirFiltro: recente no corte ausente do filtro é perdido; cobertura exige dInc anterior ao corte", () => {
  const amostra = [ped(30, "05/10/2026"), ped(29, "20/09/2026"), ped(28, "01/09/2026"), ped(27, "")];
  const r = conferirFiltro(amostra, new Set(["30"]), "2026-09-11");
  assertEquals([r.amostra_no_corte, r.perdidos_pelo_filtro, r.perdidos_amostra, r.amostra_cobre_a_janela], [2, 1, ["29"], true]);
  const s = conferirFiltro([ped(30, "05/10/2026")], new Set(["30"]), "2026-09-11");
  assertEquals([s.perdidos_pelo_filtro, s.amostra_cobre_a_janela], [0, false], "amostra só de recentes não prova a janela");
  assertEquals(r.amostra_ordem, "decrescente", "30,29,28,27 é decrescente (o 27 sem dInc ainda tem código)");
});

Deno.test("ordemDosCodigos: MEDE a ordem (crescente/decrescente/desordenada) — nunca confia no pedido", () => {
  assertEquals(ordemDosCodigos(["27", "28", "30"]), "crescente");
  assertEquals(ordemDosCodigos(["30", "29"]), "decrescente");
  assertEquals(ordemDosCodigos(["29", "31", "30"]), "desordenada");
  assertEquals(ordemDosCodigos(["29", null]), "desordenada");
  assertEquals(ordemDosCodigos(["29"]), "desordenada", "um só código não prova ordem");
  // códigos do Omie passam de 2^53: comparação em BigInt
  assertEquals(ordemDosCodigos(["12195014263", "12195017026"]), "crescente");
});

Deno.test("paginasDaCauda: as duas últimas páginas (a cauda = os mais novos na ordem padrão)", () => {
  assertEquals(paginasDaCauda(1637, 100), [16, 17]);
  assertEquals(paginasDaCauda(6213, 100), [62, 63]);
  assertEquals(paginasDaCauda(200, 100), [1, 2]);
  assertEquals(paginasDaCauda(37, 100), [1]);
  assertEquals(paginasDaCauda(0, 100), []);
});

function acomp(cod: string, incluido_em: string | null, extra: Partial<Acompanhada> = {}): Acompanhada {
  return { omie_codigo_pedido: cod, status: "aguardando", fora_da_etapa_em: null, incluido_em, ausente_rodadas: 0, ...extra };
}

Deno.test("janelaDaListagem: o corte, ou a inclusão da acompanhada ABERTA mais antiga", () => {
  assertEquals(janelaDaListagem("2026-09-11", []), "2026-09-11");
  assertEquals(janelaDaListagem("2026-09-11", [acomp("1", "2026-09-20"), acomp("2", "2026-08-01")]), "2026-08-01");
});

Deno.test("janelaDaListagem: interrompida, saída confirmada e ausente há N coletas não seguram a janela", () => {
  const velhas = [
    acomp("1", "2025-01-01", { status: "interrompida_externa" }),
    acomp("2", "2025-01-01", { fora_da_etapa_em: "2026-10-01T00:00:00Z" }),
    acomp("3", "2025-01-01", { ausente_rodadas: AUSENCIAS_PARA_SAIR_DA_JANELA }),
  ];
  assertEquals(janelaDaListagem("2026-09-11", velhas), "2026-09-11");
  assertEquals(
    janelaDaListagem("2026-09-11", [acomp("4", "2026-01-01", { ausente_rodadas: AUSENCIAS_PARA_SAIR_DA_JANELA - 1 })]),
    "2026-01-01",
    "ausente há menos de N coletas ainda segura",
  );
});

Deno.test("janelaDaListagem: aberta sem incluido_em = janela indeterminada (null → a rodada aborta)", () => {
  assertEquals(janelaDaListagem("2026-09-11", [acomp("1", null)]), null);
  assertEquals(janelaDaListagem("2026-09-11", [acomp("1", null, { status: "interrompida_externa" })]), "2026-09-11");
});

Deno.test("codigoOmie: texto acima do inteiro seguro do JS é recusado (o lote vai como número)", () => {
  assertEquals([codigoOmie("9007199254740991"), codigoOmie("9007199254740992")], ["9007199254740991", null]);
});

Deno.test("normalizarPedido: leva a inclusão (dInc) em ISO para a sync gravar", () => {
  assertEquals(normalizarPedido(ped(5, "05/10/2026"))?.incluido_em, "2026-10-05");
  assertEquals(normalizarPedido(ped(5, "31/02/2026"))?.incluido_em, null);
});

Deno.test("montarLoteSync: presentes COM repetição, suspeita = qualquer motivo, sem confirmação de saída", async () => {
  const r = await paginar(lister([pagina(3, [ped(1), ped(2)]), pagina(3, [ped(2), ped(3, "01/01/2020")])]).listar, { tetoPaginas: 5 });
  if (!r.ok) throw new Error(r.erro);
  const lote = montarLoteSync(r.listagem, "2026-09-11", new Set(["3"]));
  if (!lote) throw new Error("lote null");
  assertEquals(lote.p_presentes, [1, 2, 2, 3]);
  assertEquals([lote.p_total_de_registros, lote.p_listagem_suspeita, lote.p_confirmados_fora], [3, true, []]);
  assertEquals(lote.p_pedidos.map((p) => p.codigo_pedido), ["1", "2", "3"], "o 3 é antigo mas acompanhado: vai detalhado");
});

Deno.test("montarLoteSync: listagem completa não é suspeita; sem total legível = null (aborta)", async () => {
  const a = await paginar(lister([pagina(2, [ped(1), ped(2)])]).listar, { tetoPaginas: 5 });
  if (!a.ok) throw new Error(a.erro);
  assertEquals(montarLoteSync(a.listagem, "2026-09-11", new Set())?.p_listagem_suspeita, false);
  const b = await paginar(lister([{ tipo: "corpo", corpo: { pedido_venda_produto: [ped(1)] } }]).listar, { tetoPaginas: 5 });
  if (!b.ok) throw new Error(b.erro);
  assertEquals(montarLoteSync(b.listagem, "2026-09-11", new Set()), null);
});

// ─── C19 (plano v9): retry da página recusada por concorrência ──────────────────────────────────
// Texto real de `acoes_execucoes` (picking_fila.sincronizar_colacor, 2026-11-11 17:01).
const CONCORRENTE = "ERROR: Já existe uma requisição desse método sendo executada e você pode tentar novamente em alguns instantes.";
// O MESMO classificador que a edge usa (index.ts): o teste prova a fiação com o texto de produção.
const ehConcorrenteTeste = (erro: string) => classificarFaultCota(erro)?.tipo === "concorrente";

function roteiro(paginas: Pagina[]) {
  let chamadas = 0;
  const esperas: number[] = [];
  return {
    tentar: () => Promise.resolve(paginas[Math.min(chamadas++, paginas.length - 1)]),
    esperar: (ms: number) => {
      esperas.push(ms);
      return Promise.resolve();
    },
    chamadas: () => chamadas,
    esperas,
  };
}

Deno.test("comRetryConcorrente: concorrência na 1ª vez, corpo na 2ª → devolve o corpo após UMA espera", async () => {
  const r = roteiro([{ tipo: "erro", erro: CONCORRENTE }, { tipo: "corpo", corpo: { ok: 1 } }]);
  let retentou = 0;
  const p = await comRetryConcorrente(r.tentar, {
    esperas: ESPERAS_CONCORRENTE_MS,
    ehConcorrente: ehConcorrenteTeste,
    podeIniciar: () => true,
    esperar: r.esperar,
    aoRetentar: () => retentou++,
  });
  assertEquals(p, { tipo: "corpo", corpo: { ok: 1 } });
  assertEquals(r.chamadas(), 2);
  assertEquals(r.esperas, [5_000]);
  assertEquals(retentou, 1);
});

Deno.test("comRetryConcorrente: concorrência que persiste → esgota as esperas e marca as retentativas", async () => {
  const r = roteiro([{ tipo: "erro", erro: CONCORRENTE }]);
  const p = await comRetryConcorrente(r.tentar, {
    esperas: ESPERAS_CONCORRENTE_MS,
    ehConcorrente: ehConcorrenteTeste,
    podeIniciar: () => true,
    esperar: r.esperar,
  });
  assertEquals(p, { tipo: "erro", erro: `${CONCORRENTE} (após 3 retentativas)` });
  assertEquals(r.chamadas(), 4);
  assertEquals(r.esperas, [5_000, 10_000, 20_000]);
});

Deno.test("comRetryConcorrente: sem prazo para a espera → devolve o erro sem dormir nem chamar de novo", async () => {
  const r = roteiro([{ tipo: "erro", erro: CONCORRENTE }, { tipo: "corpo", corpo: {} }]);
  const pedidas: number[] = [];
  const p = await comRetryConcorrente(r.tentar, {
    esperas: ESPERAS_CONCORRENTE_MS,
    ehConcorrente: ehConcorrenteTeste,
    podeIniciar: (ms) => {
      pedidas.push(ms);
      return false;
    },
    esperar: r.esperar,
  });
  assertEquals(p, { tipo: "erro", erro: CONCORRENTE });
  assertEquals(r.chamadas(), 1);
  assertEquals(r.esperas, []);
  assertEquals(pedidas, [5_000]);
});

Deno.test("comRetryConcorrente: REDUNDANT, bloqueio e erro de dado NÃO são repetidos", async () => {
  for (const erro of [
    "Consumo redundante detectado. Aguarde 30 segundos (REDUNDANT)",
    "API bloqueada por consumo indevido. Aguarde 30 minutos",
    "SOAP-ERROR: Broken response from Application Server (BG)",
  ]) {
    const r = roteiro([{ tipo: "erro", erro }, { tipo: "corpo", corpo: {} }]);
    const p = await comRetryConcorrente(r.tentar, {
      esperas: ESPERAS_CONCORRENTE_MS,
      ehConcorrente: ehConcorrenteTeste,
      podeIniciar: () => true,
      esperar: r.esperar,
    });
    assertEquals(p, { tipo: "erro", erro }, `não repete: ${erro}`);
    assertEquals(r.chamadas(), 1, `uma chamada só: ${erro}`);
  }
});

Deno.test("comRetryConcorrente: 'fim' e corpo passam direto, sem espera", async () => {
  for (const pagina of [{ tipo: "fim" } as Pagina, { tipo: "corpo", corpo: [] } as Pagina]) {
    const r = roteiro([pagina]);
    const p = await comRetryConcorrente(r.tentar, {
      esperas: ESPERAS_CONCORRENTE_MS,
      ehConcorrente: ehConcorrenteTeste,
      podeIniciar: () => true,
      esperar: r.esperar,
    });
    assertEquals(p, pagina);
    assertEquals(r.esperas, []);
  }
});

// ─── v0.9: cancelado no Omie (L1) ──────────────────────────────────────────

function cancelado(codigo: number, dInc = "05/10/2026", flag: unknown = "S") {
  const p = ped(codigo, dInc);
  return { ...p, infoCadastro: { ...p.infoCadastro, cancelado: flag } };
}

Deno.test("canceladoNoOmie: só o 'S' EXATO conta (cânone _shared/omie-pedido); ausente/'N'/ilegível = vivo", () => {
  assertEquals(
    [cancelado(1), cancelado(1, undefined, " S "), cancelado(1, undefined, "N"), cancelado(1, undefined, "s"), cancelado(1, undefined, true), ped(1)]
      .map(canceladoNoOmie),
    [true, false, false, false, false, false],
  );
});

Deno.test("montarLoteSync v0.9: interrompida só volta com 'N' explícito (payload sem o campo não ressuscita)", async () => {
  const r = await paginar(
    lister([pagina(3, [ped(1), cancelado(2, undefined, "N"), ped(3)])]).listar,
    { tetoPaginas: 5 },
  );
  if (!r.ok) throw new Error(r.erro);
  // 1 e 2 são interrompidas: o 1 veio SEM o campo (fica fora), o 2 com 'N' (volta).
  const lote = montarLoteSync(r.listagem, "2026-09-11", new Set(["1", "2"]), new Set(), new Set(["1", "2"]));
  if (!lote) throw new Error("lote null");
  assertEquals([lote.p_presentes, lote.p_total_de_registros, lote.p_listagem_suspeita], [[2, 3], 2, false]);
  assertEquals(lote.p_pedidos.map((p) => p.codigo_pedido), ["2", "3"]);
});

Deno.test("montarLoteSync v0.9: cancelado sai de presentes/pedidos, total desce igual, completa segue completa", async () => {
  const r = await paginar(lister([pagina(4, [ped(1), cancelado(2), cancelado(3), ped(4)])]).listar, { tetoPaginas: 5 });
  if (!r.ok) throw new Error(r.erro);
  const lote = montarLoteSync(r.listagem, "2026-09-11", new Set(["2", "4"]));
  if (!lote) throw new Error("lote null");
  assertEquals(lote.p_presentes, [1, 4]);
  assertEquals(lote.p_total_de_registros, 2, "4 do Omie − 2 cancelados: a completude da RPC (cardinality = total) se preserva");
  assertEquals(lote.p_listagem_suspeita, false);
  assertEquals(lote.p_pedidos.map((p) => p.codigo_pedido), ["1", "4"], "cancelado não-acompanhado (3) não vira tarefa");
  assertEquals(lote.p_confirmados_fora, [2], "só o acompanhado vai como saída confirmada");
  assertEquals(lote.cancelados, 2);
});

Deno.test("montarLoteSync v0.9: tarefa já separada fica como estava (não vira saiu_da_etapa)", async () => {
  const r = await paginar(lister([pagina(2, [ped(1), cancelado(2)])]).listar, { tetoPaginas: 5 });
  if (!r.ok) throw new Error(r.erro);
  const lote = montarLoteSync(r.listagem, "2026-09-11", new Set(["2"]), new Set(["2"]));
  if (!lote) throw new Error("lote null");
  assertEquals([lote.p_presentes, lote.p_total_de_registros, lote.p_confirmados_fora, lote.cancelados], [[1, 2], 2, [], 0]);
  assertEquals(lote.p_pedidos.map((p) => p.codigo_pedido), ["1", "2"]);
});

Deno.test("montarLoteSync v0.9: listagem incompleta continua suspeita depois do filtro (nunca vira completa)", async () => {
  // Total diz 5, vieram 3 (1 cancelado): antes 3≠5; depois 2≠4 — e a suspeita veta de qualquer jeito.
  const r = await paginar(lister([pagina(5, [ped(1), cancelado(2), ped(3)])]).listar, { tetoPaginas: 5 });
  if (!r.ok) throw new Error(r.erro);
  const lote = montarLoteSync(r.listagem, "2026-09-11", new Set(["2"]));
  if (!lote) throw new Error("lote null");
  assertEquals([lote.p_listagem_suspeita, lote.p_presentes.length === lote.p_total_de_registros], [true, false]);
  // Cancelado repetido entre páginas: a repetição some com o filtro, mas a suspeita fica.
  const d = await paginar(lister([pagina(2, [ped(1), cancelado(2)]), pagina(2, [cancelado(2)])]).listar, { tetoPaginas: 5 });
  if (!d.ok) throw new Error(d.erro);
  const ld = montarLoteSync(d.listagem, "2026-09-11", new Set());
  if (!ld) throw new Error("lote null");
  assertEquals([ld.p_listagem_suspeita, ld.p_presentes, ld.p_total_de_registros], [true, [1], 0]);
});
