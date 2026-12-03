// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import { codigosComFotoVencendo, type FotoTitulo } from "../_shared/pagto-parcial.ts";
import {
  type DepsRefoto,
  ehParcelaIrma,
  inteiroDeclarado,
  lerTitulo,
  type MovimentoOmie,
  type PaginaRefoto,
  REFOTO_APOS_DIAS,
  REFOTO_MAX_PAGINAS,
  REFOTO_MAX_TITULOS,
  refotografarPagtoParcial,
  renovouFotoDoTitulo,
  rotacionar,
  SEM_TEMPO,
} from "./refoto-pagto-parcial.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

type MovTeste = MovimentoOmie & { tag?: string };
const mov = (cod: number, tag = "x"): MovTeste => ({ detalhes: { nCodTitulo: cod }, tag });

/**
 * Omie de mentira com a forma MEDIDA em 02/12/2026 (oben, `ListarMovimentos {nCodTitulo}`): cada página
 * declara `nPagina` (a pedida), `nTotPaginas`, `nRegistros` (o tamanho dela) e `nTotRegistros` (Σ);
 * além do fim, os quatro em 0 e lista vazia. `adulterar` desvia a declaração para os casos fail-closed.
 */
function omie(
  paginas: Record<number, MovTeste[][] | "null">,
  extra: Partial<DepsRefoto<MovTeste>> = {},
  adulterar?: (codigo: number, pagina: number, r: PaginaRefoto<MovTeste>) => PaginaRefoto<MovTeste>,
) {
  const gravados: Array<{ codigo: number; movimentos: MovTeste[] }> = [];
  const chamadas: string[] = [];
  const deps: DepsRefoto<MovTeste> = {
    listarPagina: (codigo, pagina) => {
      chamadas.push(`${codigo}:${pagina}`);
      const p = paginas[codigo];
      if (p === "null") return Promise.resolve(null);
      const todas = p ?? [];
      const movs = todas[pagina - 1];
      const r: PaginaRefoto<MovTeste> = movs
        ? {
          movimentos: movs,
          nPagina: pagina,
          nTotPaginas: todas.length,
          nRegistros: movs.length,
          nTotRegistros: todas.reduce((n, pg) => n + pg.length, 0),
        }
        : { movimentos: [], nPagina: 0, nTotPaginas: 0, nRegistros: 0, nTotRegistros: 0 };
      return Promise.resolve(adulterar ? adulterar(codigo, pagina, r) : r);
    },
    gravar: (codigo, movimentos) => {
      gravados.push({ codigo, movimentos });
      return Promise.resolve({ linhas: movimentos.length, fotoRenovada: true });
    },
    deveParar: () => false,
    ...extra,
  };
  return { deps, gravados, chamadas };
}

Deno.test("refoto: para no FIM DECLARADO sem pedir a página vazia (que trava o método) e grava o título de uma vez", async () => {
  // Medido: título na p1, baixas na p2, nTotPaginas = 2. A p3 (vazia) trava o ListarMovimentos 20–30 s.
  const o = omie({ 10: [[mov(10, "titulo")], [mov(10, "baixa1"), mov(10, "baixa2")]] });
  const r = await refotografarPagtoParcial([10], o.deps);
  assertEquals(o.chamadas, ["10:1", "10:2"], "não pede a p3");
  assertEquals(o.gravados.length, 1, "uma gravação por título");
  assertEquals(o.gravados[0].movimentos.map((m) => m.tag), ["titulo", "baixa1", "baixa2"], "tudo junto");
  assertEquals([r.pedidos, r.relidos, r.linhas], [1, 1, 3], "contagem");
});

Deno.test("refoto: vários títulos em sequência — NENHUMA chamada vazia no passe inteiro", async () => {
  const o = omie({ 11: [[mov(11)], [mov(11)]], 12: [[mov(12)], [mov(12), mov(12), mov(12)]], 13: [[mov(13)]] });
  const r = await refotografarPagtoParcial([11, 12, 13], o.deps);
  assertEquals(o.chamadas, ["11:1", "11:2", "12:1", "12:2", "13:1"], "só páginas declaradas");
  assertEquals([r.relidos, r.linhas, r.adiados], [3, 7, 0], "os três relidos");
});

Deno.test("refoto: Omie sem resposta NÃO grava nada do título (nem as páginas já lidas) e ENCERRA o passe", async () => {
  // Insistir com outro título dentro da trégua do Omie renova a trava (REDUNDANT → bloqueio): o resto fica adiado.
  const o = omie({ 20: [[mov(20)], [mov(20)]], 21: [[mov(21)]], 22: [[mov(22)]] }, {
    listarPagina: (codigo, pagina) => {
      o.chamadas.push(`${codigo}:${pagina}`);
      if (codigo === 20 && pagina === 2) return Promise.resolve(null);
      return Promise.resolve({ movimentos: [mov(codigo)], nPagina: pagina, nTotPaginas: 2, nRegistros: 1, nTotRegistros: 2 });
    },
  });
  const r = await refotografarPagtoParcial([20, 21, 22], o.deps);
  assertEquals(o.gravados, [], "o 20 não grava parcial");
  assertEquals(o.chamadas, ["20:1", "20:2"], "nenhuma chamada depois da falha");
  assertEquals([r.falhas, r.relidos, r.adiados, r.interrompido], [1, 0, 2, true], "contado: 21 e 22 adiados");
});

Deno.test("refoto: filtro ignorado (movimento de OUTRO título) → não grava o título", async () => {
  const o = omie({ 30: [[mov(30), mov(999)]] });
  const r = await refotografarPagtoParcial([30], o.deps);
  assertEquals(o.gravados, [], "nada gravado");
  assertEquals(r.filtro_ignorado, 1, "contado");
});

Deno.test("refoto: código e declaração como string do Omie contam", async () => {
  const o = omie({ 31: [[{ detalhes: { nCodTitulo: "31" } }]] }, {}, (_c, _p, r) => ({
    ...r,
    nPagina: String(r.nPagina),
    nTotPaginas: String(r.nTotPaginas),
    nRegistros: String(r.nRegistros),
    nTotRegistros: String(r.nTotRegistros),
  }));
  const r = await refotografarPagtoParcial([31], o.deps);
  assertEquals([r.relidos, r.filtro_ignorado, r.contagem_divergente], [1, 0, 0], "string numérica igual");
});

Deno.test("refoto: título sem movimento (p1 com zero EXPLÍCITO, que arma o resfriamento) → nada gravado, o passe SEGUE", async () => {
  const o = omie({ 41: [[mov(41)]] });
  const r = await refotografarPagtoParcial([40, 41], o.deps);
  assertEquals(o.gravados.map((g) => g.codigo), [41], "o 41 é relido (a política espera a trava)");
  assertEquals([r.sem_movimento, r.relidos, r.adiados, r.interrompido], [1, 1, 0, false], "contado");
});

Deno.test("refoto: vazia SEM zero explícito (não armou o resfriamento) → ENCERRA o passe e segura o CP", async () => {
  const o = omie({ 41: [[mov(41)]] }, {}, (c, _p, r) => (c === 40 ? { movimentos: [], nTotRegistros: 3 } : r));
  const r = await refotografarPagtoParcial([40, 41], o.deps);
  assertEquals(o.chamadas, ["40:1"], "o 41 não é chamado dentro da trava");
  assertEquals([r.contagem_divergente, r.adiados, r.interrompido], [1, 1, true], "interrompido");
});

// ── Fail-closed: a declaração só vale com TODA a coerência. Cada caso tira UMA perna dela. ──
const CASOS_DIVERGENTES: Array<[string, (c: number, p: number, r: PaginaRefoto<MovTeste>) => PaginaRefoto<MovTeste>]> = [
  ["nTotRegistros maior que o lido (baixa faltando)", (_c, _p, r) => ({ ...r, nTotRegistros: 4 })],
  ["nTotRegistros menor que o lido", (_c, _p, r) => ({ ...r, nTotRegistros: 2 })],
  ["nRegistros ≠ tamanho da página (truncada)", (_c, p, r) => (p === 2 ? { ...r, nRegistros: 3 } : r)],
  ["nPagina ≠ a pedida", (_c, p, r) => (p === 2 ? { ...r, nPagina: 1 } : r)],
  ["nTotPaginas muda entre páginas", (_c, p, r) => (p === 2 ? { ...r, nTotPaginas: 3 } : r)],
  ["nTotRegistros muda entre páginas", (_c, p, r) => (p === 2 ? { ...r, nTotRegistros: 4 } : r)],
  ["declaração ausente", (_c, _p, r) => ({ movimentos: r.movimentos })],
  ["nTotPaginas = 0 com movimentos", (_c, _p, r) => ({ ...r, nTotPaginas: 0 })],
  ["nTotRegistros nulo", (_c, _p, r) => ({ ...r, nTotRegistros: null })],
  ["nTotPaginas fracionário", (_c, _p, r) => ({ ...r, nTotPaginas: 1.5 })],
];
for (const [nome, adulterar] of CASOS_DIVERGENTES) {
  Deno.test(`refoto fail-closed: ${nome} → não grava, contado, o passe SEGUE (não houve vazia)`, async () => {
    const o = omie({ 50: [[mov(50)], [mov(50), mov(50)]], 51: [[mov(51)]] }, {}, (c, p, r) => (c === 50 ? adulterar(c, p, r) : r));
    const r = await refotografarPagtoParcial([50, 51], o.deps);
    assertEquals(o.gravados.map((g) => g.codigo), [51], "só o 51 grava");
    assertEquals([r.contagem_divergente, r.relidos, r.adiados, r.interrompido], [1, 1, 0, false], "contado");
  });
}

Deno.test("refoto fail-closed: vazia DENTRO do intervalo (declarando registros) → divergente e ENCERRA o passe", async () => {
  // A página vazia declara nTotRegistros > 0: `respostaVazia` não arma o resfriamento → o próximo bateria na trava.
  const o = omie({ 52: [[mov(52)], [], [mov(52)]], 53: [[mov(53)]] });
  const r = await refotografarPagtoParcial([52, 53], o.deps);
  assertEquals(o.gravados, [], "nada gravado");
  assertEquals(o.chamadas, ["52:1", "52:2"], "o 53 não é chamado");
  assertEquals([r.contagem_divergente, r.adiados, r.interrompido], [1, 1, true], "contado");
});

Deno.test("refoto fail-closed: vazia DENTRO do intervalo com zero explícito → divergente; o passe segue (resfriamento armado)", async () => {
  const o = omie({ 54: [[mov(54)], [mov(54)]], 55: [[mov(55)]] }, {}, (c, p, r) =>
    c === 54 && p === 2 ? { movimentos: [], nPagina: 0, nTotPaginas: 0, nRegistros: 0, nTotRegistros: 0 } : r);
  const r = await refotografarPagtoParcial([54, 55], o.deps);
  assertEquals(o.gravados.map((g) => g.codigo), [55], "nada do 54");
  assertEquals([r.contagem_divergente, r.relidos, r.interrompido], [1, 1, false], "contado");
});

Deno.test("refoto: declaração além do teto → não grava e não pagina (anti-runaway)", async () => {
  const sempre = Array.from({ length: REFOTO_MAX_PAGINAS + 5 }, () => [mov(60)]);
  const o = omie({ 60: sempre });
  const r = await refotografarPagtoParcial([60], o.deps);
  assertEquals(o.gravados, [], "nada gravado");
  assertEquals(r.paginas_demais, 1, "contado");
  assertEquals(o.chamadas, ["60:1"], "parou na declaração");
});

Deno.test("refoto: gravação que lança vira falha contada e encerra o passe (nunca lança)", async () => {
  const o = omie({ 70: [[mov(70)]], 71: [[mov(71)]] }, {
    gravar: (codigo, movimentos) =>
      codigo === 70 ? Promise.reject(new Error("upsert falhou")) : Promise.resolve({ linhas: movimentos.length, fotoRenovada: true }),
  });
  const r = await refotografarPagtoParcial([70, 71], o.deps);
  assertEquals([r.falhas, r.relidos, r.linhas, r.adiados], [1, 0, 0, 1], "70 falha, 71 adiado");
});

Deno.test("refoto: filtro_ignorado NÃO encerra o passe (não é recusa nem vazia do Omie)", async () => {
  const o = omie({ 81: [[mov(81), mov(999)]], 82: [[mov(82)]] });
  const r = await refotografarPagtoParcial([81, 82], o.deps);
  assertEquals([r.filtro_ignorado, r.relidos, r.adiados], [1, 1, 0], "segue até o 82");
});

Deno.test("refoto: deveParar adia o resto (contado) — o próximo ciclo os seleciona de novo", async () => {
  let lidos = 0;
  const o = omie({ 90: [[mov(90)]], 91: [[mov(91)]], 92: [[mov(92)]] }, {
    gravar: (_c, m) => { lidos++; return Promise.resolve({ linhas: m.length, fotoRenovada: true }); },
    deveParar: () => lidos >= 1,
  });
  const r = await refotografarPagtoParcial([90, 91, 92], o.deps);
  assertEquals([r.relidos, r.adiados], [1, 2], "1 relido, 2 adiados");
});

Deno.test("refoto: teto de títulos por passe; códigos repetidos contam uma vez", async () => {
  const cods = Array.from({ length: REFOTO_MAX_TITULOS + 3 }, (_, i) => 1000 + i);
  const pags: Record<number, MovTeste[][]> = {};
  for (const c of cods) pags[c] = [[mov(c)]];
  const o = omie(pags);
  const r = await refotografarPagtoParcial([...cods, cods[0]], o.deps);
  assertEquals([r.pedidos, r.relidos, r.adiados], [REFOTO_MAX_TITULOS + 3, REFOTO_MAX_TITULOS, 3], "teto");
});

Deno.test("inteiroDeclarado: ausente/lixo NÃO é zero", () => {
  assertEquals([0, "0", 2, "2"].map(inteiroDeclarado), [0, 0, 2, 2]);
  assertEquals([undefined, null, "", " ", "x", -1, 1.5, NaN, true, {}].map(inteiroDeclarado), Array(10).fill(null));
});

Deno.test("refoto: SEM_TEMPO antes de QUALQUER página (inclusive a 2ª) adia o título e os seguintes, sem gravar parcial", async () => {
  const o = omie({ 100: [[mov(100)], [mov(100)]], 101: [[mov(101)]] }, {
    listarPagina: (codigo, pagina) => {
      o.chamadas.push(`${codigo}:${pagina}`);
      if (pagina === 2) return Promise.resolve(SEM_TEMPO);
      return Promise.resolve({ movimentos: [mov(codigo)], nPagina: 1, nTotPaginas: 2, nRegistros: 1, nTotRegistros: 2 });
    },
  });
  const r = await refotografarPagtoParcial([100, 101], o.deps);
  assertEquals(o.gravados, [], "nada gravado do 100");
  assertEquals(o.chamadas, ["100:1", "100:2"], "o 101 não começa");
  assertEquals([r.adiados, r.falhas, r.relidos, r.interrompido], [2, 0, 0, false], "adiados, não falha do Omie");
});

Deno.test("refoto: gravou mas a foto da ótica do título NÃO renovou → não conta como relido", async () => {
  const o = omie({ 110: [[mov(110)]], 111: [[mov(111)]] }, {
    gravar: (codigo, m) => Promise.resolve({ linhas: m.length, fotoRenovada: codigo === 111 }),
  });
  const r = await refotografarPagtoParcial([110, 111], o.deps);
  assertEquals([r.relidos, r.sem_foto_renovada, r.linhas], [1, 1, 2], "só o 111 é entrega");
});

Deno.test("renovouFotoDoTitulo: exige linha GRAVADA da ótica do título, do mesmo código, com aberto finito", () => {
  const cr = { categoria_descricao: "CONTA_A_RECEBER", omie_codigo_lancamento: 7, resumo_val_aberto: 10 };
  const baixa = { categoria_descricao: "CONTA_CORRENTE_REC", omie_codigo_lancamento: 7, resumo_val_aberto: 10 };
  assertEquals(renovouFotoDoTitulo("CR", 7, 1, [cr]), true);
  assertEquals(renovouFotoDoTitulo("CR", 7, 1, [baixa]), false, "baixa sozinha não renova");
  assertEquals(renovouFotoDoTitulo("CP", 7, 1, [cr]), false, "ótica errada");
  assertEquals(renovouFotoDoTitulo("CR", 8, 1, [cr]), false, "outro código");
  assertEquals(renovouFotoDoTitulo("CR", 7, 0, [cr]), false, "nada gravado");
  assertEquals(renovouFotoDoTitulo("CR", 7, 1, [{ ...cr, resumo_val_aberto: null }]), false, "aberto ausente");
  assertEquals(renovouFotoDoTitulo("CR", 7, 1, [{ ...cr, resumo_val_aberto: NaN }]), false, "aberto lixo");
});

Deno.test("rotacionar: cada semente começa num ponto diferente e todos passam pelo 1º lugar", () => {
  assertEquals(rotacionar([1, 2, 3], 0), [1, 2, 3]);
  assertEquals(rotacionar([1, 2, 3], 1), [2, 3, 1]);
  assertEquals(rotacionar([1, 2, 3], 5), [3, 1, 2]);
  assertEquals(rotacionar([1, 2, 3], -1), [3, 1, 2]);
  assertEquals(rotacionar([], 4), []);
  const primeiros = new Set([0, 1, 2, 3].map((k) => rotacionar([9, 8, 7, 6], k)[0]));
  assertEquals(primeiros.size, 4, "nenhum título fica preso em 1º");
});

Deno.test("refoto: um título vazio PERMANENTE não bloqueia a fila — com a rotação, os outros são relidos em passes seguintes", async () => {
  const fila = [200, 201, 202];
  const relidos = new Set<number>();
  for (let passe = 0; passe < fila.length; passe++) {
    const o = omie({ 201: [[mov(201)]], 202: [[mov(202)]] }); // 200 = vazio permanente
    await refotografarPagtoParcial(rotacionar(fila, passe), o.deps);
    for (const g of o.gravados) relidos.add(g.codigo);
  }
  assertEquals([...relidos].sort(), [201, 202]);
});

Deno.test("prazo: foto lida no dia SP D é relida em D+2 — a meta 'foto ≤ 2 dias' nunca vence entre dois dias de ciclo (Codex P1)", () => {
  const f = (lido: string): FotoTitulo => ({
    omie_codigo_lancamento: 1, categoria_descricao: "CONTA_A_RECEBER", resumo_val_aberto: 10, resumo_lido_em: lido, data_movimento: "2026-11-20",
  });
  const lida0212 = f("2026-12-02T15:00:00+00"); // 02/12 SP
  assertEquals(codigosComFotoVencendo([1], [lida0212], "CR", "2026-12-03", REFOTO_APOS_DIAS), [], "D+1 fica");
  assertEquals(codigosComFotoVencendo([1], [lida0212], "CR", "2026-12-04", REFOTO_APOS_DIAS), [1], "D+2 relida");
});

Deno.test("refoto: vazia com \"00\" (que NÃO arma o resfriamento) ENCERRA o passe — o leitor de zero é o mesmo da política", async () => {
  const o = omie({ 301: [[mov(301)]] }, {}, (c, _p, r) => (c === 300 ? { movimentos: [], nPagina: "00", nTotPaginas: "00", nRegistros: "00", nTotRegistros: "00" } : r));
  const r = await refotografarPagtoParcial([300, 301], o.deps);
  assertEquals(o.chamadas, ["300:1"], "o 301 não é chamado dentro da trava");
  assertEquals([r.contagem_divergente, r.sem_movimento, r.interrompido], [1, 0, true], "não é sem_movimento");
});

// ── v1.33: parcela irmã do mesmo parcelamento (medido na colacor em 03/12, CR 4751581844) ──────────────────
const irma = (cod: number, grupo: unknown, tag = "irma"): MovTeste => ({ detalhes: { nCodTitulo: cod, nCodTitRepet: grupo }, tag });

Deno.test("refoto v1.33: forma MEDIDA — p1 traz a parcela 002 do grupo; grava só o título pedido e a contagem fecha", async () => {
  // p1: o título (nCodTitRepet = ele mesmo) + a irmã 002/002; p2: as 4 baixas. nTotRegistros = 6 (conta a irmã).
  const o = omie({
    4751581844: [
      [irma(4751581844, 4751581844, "titulo"), irma(4751581845, 4751581844)],
      [mov(4751581844, "b1"), mov(4751581844, "b2"), mov(4751581844, "b3"), mov(4751581844, "b4")],
    ],
  });
  const r = await refotografarPagtoParcial([4751581844], o.deps);
  assertEquals(o.chamadas, ["4751581844:1", "4751581844:2"], "não pede a vazia");
  assertEquals(o.gravados.length, 1, "uma gravação");
  assertEquals(o.gravados[0].movimentos.map((m) => m.tag), ["titulo", "b1", "b2", "b3", "b4"], "a irmã NÃO é gravada");
  assertEquals([r.relidos, r.linhas, r.filtro_ignorado, r.contagem_divergente], [1, 5, 0, 0], "relido");
});

Deno.test("refoto v1.33: outro título que NÃO é do grupo pedido segue invalidando a leitura", async () => {
  for (const grupo of [999, null, undefined, "", "lixo", 4751581845]) {
    const o = omie({ 70: [[mov(70, "titulo"), irma(71, grupo)]] });
    const r = await refotografarPagtoParcial([70], o.deps);
    assertEquals([o.gravados.length, r.filtro_ignorado], [0, 1], `grupo ${String(grupo)} → filtro_ignorado`);
  }
});

Deno.test("refoto v1.33: só irmãs, nenhuma linha do título pedido → nada gravado", async () => {
  const o = omie({ 70: [[irma(71, 70), irma(72, 70)]] });
  const r = await refotografarPagtoParcial([70], o.deps);
  assertEquals([o.gravados.length, r.relidos, r.contagem_divergente], [0, 0, 1], "divergente, não relido");
});

Deno.test("refoto v1.33: a irmã CONTA na conferência — declaração que a exclui é divergente", async () => {
  const o = omie({ 70: [[mov(70, "titulo"), irma(71, 70)]] }, {}, (_c, _p, r) => ({ ...r, nTotRegistros: 1 }));
  const r = await refotografarPagtoParcial([70], o.deps);
  assertEquals([o.gravados.length, r.contagem_divergente], [0, 1], "Σ recebidos ≠ declarado");
});

Deno.test("ehParcelaIrma: outro código com grupo = pedido; string numérica conta; o próprio título nunca é irmão", () => {
  assertEquals(ehParcelaIrma(irma(71, 70), 70), true, "irmã");
  assertEquals(ehParcelaIrma(irma(71, "70"), 70), true, "grupo em string");
  assertEquals(ehParcelaIrma(irma(70, 70), 70), false, "o próprio título");
  assertEquals(ehParcelaIrma(irma(71, null), 70), false, "sem grupo");
  assertEquals(ehParcelaIrma({ detalhes: null }, 70), false, "sem detalhes");
});

Deno.test("v1.33 Codex P0: a confirmação de ausência (lerTitulo sem aceitarIrmas) segue ESTRITA — irmã é filtro_ignorado e fica nas parciais", async () => {
  const o = omie({ 70: [[mov(70, "titulo"), irma(71, 70, "irma")]] });
  const l = await lerTitulo(70, o.deps);
  assertEquals(l.ok, false, "não lê");
  if (!l.ok) {
    assertEquals(l.motivo, "filtro_ignorado", "motivo");
    assertEquals((l.parciais ?? []).map((m) => (m as MovTeste).tag), ["titulo", "irma"], "a irmã é prova de vida");
  }
  const so = await lerTitulo(70, o.deps, { aceitarIrmas: true });
  assertEquals(so.ok, true, "a re-foto aceita");
});

Deno.test("v1.33 Codex P1: código do título nulo/vazio/zero/negativo/lixo NÃO é irmã — filtro_ignorado", async () => {
  for (const cod of [null, "", 0, -5, "lixo", undefined]) {
    assertEquals(ehParcelaIrma({ detalhes: { nCodTitulo: cod, nCodTitRepet: 70 } }, 70), false, `nCodTitulo ${String(cod)}`);
    const o = omie({ 70: [[mov(70, "titulo"), { detalhes: { nCodTitulo: cod, nCodTitRepet: 70 }, tag: "?" }]] });
    const r = await refotografarPagtoParcial([70], o.deps);
    assertEquals([o.gravados.length, r.filtro_ignorado], [0, 1], `nCodTitulo ${String(cod)} → nada gravado`);
  }
});

Deno.test("v1.33 Codex P2: a MESMA irmã repetida entre páginas não fecha a contagem no lugar de linha omitida", async () => {
  const o = omie({ 70: [[mov(70, "titulo"), irma(71, 70)], [irma(71, 70)]] });
  const r = await refotografarPagtoParcial([70], o.deps);
  assertEquals([o.gravados.length, r.contagem_divergente, r.relidos], [0, 1, 0], "divergente");
});
