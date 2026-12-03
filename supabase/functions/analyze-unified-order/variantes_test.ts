// Testa o CÓDIGO REAL de variantes.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/analyze-unified-order/
//
// Foco (PR 3.1): uma variante por item (o par Oben/Colacor não duplica), ambíguo fica para o
// vendedor (resgate e embalagem só escolhem com UM candidato) e nada some sem motivo.
import {
  type CandidatoCatalogo,
  codigoCanonico,
  codigosDoSku,
  codigosNaEvidencia,
  colapsarMesmoCodigo,
  exigirCodigoExato,
  indicePorCodigo,
  filtrarParaResgate,
  MAX_CANDIDATOS_AMBIGUOS,
  normalizarCodigo,
  representantesPorCodigo,
  resolverCandidatos,
  sugestoesDeAmbiguo,
} from "./variantes.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(
      `${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`,
    );
  }
}

const LT_OBEN: CandidatoCatalogo = { id: "lt-o", codigo: "DR.4403LT", descricao: "THINNER DR.4403LT", account: "oben", estoque: 2 };
const LT_COLA: CandidatoCatalogo = { id: "lt-c", codigo: "DR.4403LT", descricao: "THINNER DR.4403LT", account: "colacor", estoque: 50 };
const L5_OBEN: CandidatoCatalogo = { id: "l5-o", codigo: "DR.4403L5", descricao: "THINNER DR.4403L5", account: "oben", estoque: 9 };
const GL_OBEN: CandidatoCatalogo = { id: "gl-o", codigo: "DR.4403GL", descricao: "THINNER DR.4403GL", account: "oben", estoque: 9 };

const FO5_BH: CandidatoCatalogo = { id: "fo5", codigo: "FO5.6717.00BH", descricao: "VERNIZ PU FOSCO FO5.6717.00BH", account: "oben", estoque: 3 };
const FO10_BH: CandidatoCatalogo = { id: "fo10", codigo: "FO10.6717.00BH", descricao: "VERNIZ PU FOSCO FO10.6717.00BH", account: "oben", estoque: 3 };

const catalogo = new Map([LT_OBEN, LT_COLA, L5_OBEN, GL_OBEN, FO5_BH, FO10_BH].map((c) => [c.id, c]));

// ─────────────────────────── representantes / resolver ───────────────────────────

Deno.test("representantesPorCodigo: o par Oben/Colacor vira UM, na conta que cobre o pedido", () => {
  const reps = representantesPorCodigo([LT_OBEN, LT_COLA], 10);
  assertEquals(reps.map((r) => r.id), ["lt-c"], "10 unidades: só a Colacor (50) cobre");
  assertEquals(representantesPorCodigo([LT_OBEN, LT_COLA], 2).map((r) => r.id), ["lt-o"], "2 unidades: as duas cobrem, vence o menor saldo");
});

Deno.test("resolverCandidatos: um código distinto resolve, mesmo vindo nas duas empresas", () => {
  const r = resolverCandidatos([LT_OBEN, LT_COLA], 1);
  assertEquals(r.tipo, "unico");
});

Deno.test("resolverCandidatos: dois códigos distintos são AMBÍGUOS — nunca o primeiro da lista", () => {
  const r = resolverCandidatos([LT_OBEN, L5_OBEN], 1);
  assertEquals(r.tipo, "ambiguo");
  if (r.tipo === "ambiguo") assertEquals(r.candidatos.map((c) => c.id), ["lt-o", "l5-o"]);
});

// P0 da revisão do PR 3.3 (prod, psql-ro 2026-11-30): o código colide entre as contas com produtos
// DIFERENTES — 423 códigos nas duas, só 46 com a mesma descrição.
const FOLHA_COLA: CandidatoCatalogo = { id: "folha", codigo: "PRD03206", descricao: "FOLHA DE LIXA CA331 P120", account: "colacor", estoque: 0 };
const BASE_OBEN: CandidatoCatalogo = { id: "base", codigo: "PRD03206", descricao: "BASE POLIESTER ALUMINIO PRATA ENSEADA FORD 2007", account: "oben", estoque: 12 };

Deno.test("P0: mesmo código, descrição diferente NÃO é par — não troca a folha de lixa pela base poliéster", () => {
  // Controle: com a MESMA descrição o par existe e a conta que cobre vence (o 1º teste deste arquivo).
  assertEquals(representantesPorCodigo([LT_OBEN, LT_COLA], 10).length, 1, "controle");
  const reps = representantesPorCodigo([FOLHA_COLA, BASE_OBEN], 10);
  assertEquals(reps.map((r) => r.id), ["folha", "base"], "viraram UM pelo código");
  assertEquals(resolverCandidatos([FOLHA_COLA, BASE_OBEN], 10).tipo, "ambiguo");
});

Deno.test("P0: colapsarMesmoCodigo não funde produtos distintos de mesmo código", () => {
  const cat = new Map([FOLHA_COLA, BASE_OBEN].map((c) => [c.id, c]));
  const { unicos, sugestoes } = colapsarMesmoCodigo([
    { product_id: "folha", quantity: 10, quantidade_inferida: false, account: "colacor" },
    { product_id: "base", quantity: 10, quantidade_inferida: false, account: "oben" },
  ], cat, grupos());
  assertEquals(unicos.map((u) => u.product_id), ["folha", "base"]);
  assertEquals(sugestoes, []);
});

Deno.test("resolverCandidatos: lista vazia é nenhum", () => {
  assertEquals(resolverCandidatos([], 1).tipo, "nenhum");
});

// ─────────────────────────────── filtro do resgate ───────────────────────────────

Deno.test("filtrarParaResgate: o prefixo é brando — não zera a lista quando não casa nenhum", () => {
  assertEquals(filtrarParaResgate([LT_OBEN, L5_OBEN], "FO").map((c) => c.id), ["lt-o", "l5-o"]);
});

// ─────────────────────────────── sugestões de ambíguo ───────────────────────────────

Deno.test("sugestoesDeAmbiguo: carrega quantidade e marca de inferida, e respeita o teto", () => {
  const muitos = Array.from({ length: 10 }, (_, i) => ({ ...LT_OBEN, id: `x${i}`, codigo: `C${i}` }));
  const s = sugestoesDeAmbiguo({ descricao: "thinner", quantity: 3, quantidade_inferida: false }, muitos, "motivo", "g7");
  assertEquals(s.length, MAX_CANDIDATOS_AMBIGUOS);
  assertEquals(s[0].quantity, 3);
  assertEquals(s[0].quantidade_inferida, false);
  assertEquals(s[0].reason, "motivo");
  assertEquals(new Set(s.map((x) => x.grupo)), new Set(["g7"]), "todas as alternativas no MESMO grupo");
});

// ─────────────────────────────── colapsar mesmo código ───────────────────────────────

Deno.test("colapsarMesmoCodigo: a IA devolve Oben E Colacor do mesmo item — sai UM (o 'adicionar tudo' não duplica)", () => {
  const { unicos, sugestoes } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 10, quantidade_inferida: false, account: "oben" },
    { product_id: "lt-c", quantity: 10, quantidade_inferida: false, account: "colacor" },
  ], catalogo, grupos());
  assertEquals(unicos.length, 1);
  assertEquals(unicos[0].product_id, "lt-c", "a conta é a que cobre as 10, não a primeira listada");
  assertEquals(unicos[0].account, "colacor");
  assertEquals(sugestoes, []);
});

Deno.test("colapsarMesmoCodigo: a marca de inferida não se perde no colapso", () => {
  const { unicos } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 1, quantidade_inferida: false },
    { product_id: "lt-c", quantity: 1, quantidade_inferida: true },
  ], catalogo, grupos());
  assertEquals(unicos[0].quantidade_inferida, true);
});

Deno.test("colapsarMesmoCodigo: mesmo código com quantidades DIFERENTES vira sugestão (o vendedor decide)", () => {
  const { unicos, sugestoes } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 2 },
    { product_id: "lt-c", quantity: 5 },
  ], catalogo, grupos());
  assertEquals(unicos, []);
  assertEquals(sugestoes.map((s) => s.quantity), [2, 5]);
});

Deno.test("colapsarMesmoCodigo: códigos distintos e item fora do catálogo passam intactos, na ordem", () => {
  const { unicos } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 1 },
    { product_id: "fantasma", quantity: 1 },
    { product_id: "l5-o", quantity: 1 },
  ], catalogo, grupos());
  assertEquals(unicos.map((u) => u.product_id), ["lt-o", "fantasma", "l5-o"]);
});

// ──────────────── #4413 PR 3: código exato, família e grupo (o vendedor escolhe) ────────────────

const LT_AZUL: CandidatoCatalogo = { id: "az", codigo: "PRD00901", descricao: "BASE PU AZUL BP.7710LT", account: "oben", estoque: 5 };
const LT_VERDE: CandidatoCatalogo = { id: "vd", codigo: "PRD00902", descricao: "BASE PU VERDE BP.7710LT", account: "oben", estoque: 5 };
const SOZINHO: CandidatoCatalogo = { id: "so", codigo: "PRD00950", descricao: "SELADORA SD.9911LT", account: "oben", estoque: 5 };
const TODOS = [LT_OBEN, LT_COLA, L5_OBEN, GL_OBEN, FO5_BH, FO10_BH, LT_AZUL, LT_VERDE, SOZINHO];
const CONHECIDO = new Map(TODOS.map((c) => [c.id, c]));

Deno.test("codigoCanonico/codigosDoSku: igualdade de TOKEN, nunca substring — 'DR' e '4403' não são DR.4403LT", () => {
  assertEquals(codigoCanonico("DR.4403LT"), "dr4403lt");
  assertEquals(codigoCanonico(4403), "", "não-string não vira código");
  const c = codigosDoSku(LT_OBEN);
  assertEquals(c.has("dr4403lt"), true);
  assertEquals(c.has("dr"), false);
  assertEquals(c.has("4403"), false);
  assertEquals(codigosDoSku({ codigo: "PRD1", descricao: "FOLHA DE LIXA CA331 P120" }).has("p120"), true);
});

Deno.test("codigosNaEvidencia: palavra e junção de vizinhas ('DR 4403 LT'), sem pontuação", () => {
  const e = codigosNaEvidencia(["2 thinner DR 4403 LT,", null, "FO5.6717.00BH"]);
  assertEquals(e.has("dr4403lt"), true);
  assertEquals(e.has("fo5671700bh"), true);
  assertEquals(e.has("dr4403l5"), false);
  assertEquals(codigosNaEvidencia(["DR4403 LT"]).has("dr4403lt"), true, "junção de 2");
});

function grupos() {
  let n = 0;
  return () => `g${++n}`;
}

Deno.test("P0-1: '4403' sem o código exato — a lata que a IA escolheu vira sugestão com a família", () => {
  const ev = codigosNaEvidencia(["3 latas de thinner 4403"]);
  const r = exigirCodigoExato([{ product_id: "lt-o", quantity: 3 }], TODOS, CONHECIDO, ev, indicePorCodigo(TODOS), grupos());
  assertEquals(r.mantidos, [], "'lata' não decide mais nada");
  assertEquals(r.ambiguos, 1);
  assertEquals(r.sugestoes.map((s) => s.product_id), ["lt-o", "l5-o", "gl-o"], "a escolhida + LT/L5/GL (o par da outra conta não repete)");
  assertEquals(new Set(r.sugestoes.map((s) => s.grupo)).size, 1, "um item = um grupo");
});

Deno.test("P0-1: o código exato do SKU no pedido mantém o item", () => {
  const ev = codigosNaEvidencia(["3x DR.4403LT"]);
  const r = exigirCodigoExato([{ product_id: "lt-o", quantity: 3 }], TODOS, CONHECIDO, ev, indicePorCodigo(TODOS), grupos());
  assertEquals(r.mantidos.map((m) => m.product_id), ["lt-o"]);
  assertEquals(r.sugestoes, []);
});

Deno.test("P0-1: o código exato de OUTRA embalagem não confirma a que a IA escolheu", () => {
  const ev = codigosNaEvidencia(["DR.4403L5"]);
  const r = exigirCodigoExato([{ product_id: "lt-o", quantity: 1 }], TODOS, CONHECIDO, ev, indicePorCodigo(TODOS), grupos());
  assertEquals(r.mantidos, []);
  assertEquals(r.ambiguos, 1);
});

Deno.test("P0-1: duas cores com o MESMO código de embalagem — o código não desempata, o vendedor escolhe", () => {
  const ev = codigosNaEvidencia(["2 BP.7710LT azul"]);
  const r = exigirCodigoExato([{ product_id: "az", quantity: 2 }], TODOS, CONHECIDO, ev, indicePorCodigo(TODOS), grupos());
  assertEquals(r.mantidos, []);
  assertEquals(r.sugestoes.map((s) => s.product_id), ["az", "vd"]);
});

Deno.test("P0-1 (decisão 12-03): produto SEM irmão e sem código exato vira sugestão sozinho", () => {
  const r = exigirCodigoExato([{ product_id: "so", quantity: 1 }], TODOS, CONHECIDO, codigosNaEvidencia(["seladora 9911"]), indicePorCodigo(TODOS), grupos());
  assertEquals(r.mantidos, []);
  assertEquals(r.ambiguos, 1);
  assertEquals(r.sugestoes.map((s) => s.product_id), ["so"]);
  assertEquals(/código exato/.test(r.sugestoes[0].reason), true);
  // Controle: com o código exato dele no pedido, entra.
  const ok = exigirCodigoExato([{ product_id: "so", quantity: 1 }], TODOS, CONHECIDO, codigosNaEvidencia(["seladora SD.9911LT"]), indicePorCodigo(TODOS), grupos());
  assertEquals(ok.mantidos.map((m) => m.product_id), ["so"]);
});

Deno.test("P0-1: o par Oben/Colacor do MESMO produto não é família — o código exato vale para o par", () => {
  const cat = [LT_OBEN, LT_COLA];
  const conhecido = new Map(cat.map((c) => [c.id, c]));
  const r = exigirCodigoExato([{ product_id: "lt-o", quantity: 1 }], cat, conhecido, codigosNaEvidencia(["1 DR.4403LT"]), indicePorCodigo(cat), grupos());
  assertEquals(r.mantidos.map((m) => m.product_id), ["lt-o"]);
  const sem = exigirCodigoExato([{ product_id: "lt-o", quantity: 1 }], cat, conhecido, new Set(), indicePorCodigo(cat), grupos());
  assertEquals(sem.mantidos, []);
});

Deno.test("Codex r2 #3: 'SELADORA LATA INCOLOR' × 'GALÃO' — irmão que o texto não detecta, e mesmo assim o vendedor confirma", () => {
  const lata: CandidatoCatalogo = { id: "sl", codigo: "PRD07001", descricao: "SELADORA LATA INCOLOR", account: "oben", estoque: 5 };
  const galao: CandidatoCatalogo = { id: "sg", codigo: "PRD07002", descricao: "SELADORA GALÃO INCOLOR", account: "oben", estoque: 5 };
  const cat = [lata, galao];
  const r = exigirCodigoExato([{ product_id: "sl", quantity: 2 }], cat, new Map(cat.map((c) => [c.id, c])), codigosNaEvidencia(["2 galões de seladora incolor"]), indicePorCodigo(cat), grupos());
  assertEquals(r.mantidos, []);
  assertEquals(r.sugestoes.map((s) => s.product_id), ["sl"]);
});

Deno.test("irmãos oferecidos: pelo SEGUNDO número de 4+ dígitos e pela descrição que só muda na última palavra", () => {
  const a: CandidatoCatalogo = { id: "a", codigo: "PRD1", descricao: "THINNER 2025 DR.4403LT", account: "oben", estoque: 5 };
  const b: CandidatoCatalogo = { id: "b", codigo: "PRD2", descricao: "THINNER DR.4403L5", account: "oben", estoque: 5 };
  const c: CandidatoCatalogo = { id: "c", codigo: "PRD3", descricao: "SELADORA INCOLOR LT", account: "oben", estoque: 5 };
  const d: CandidatoCatalogo = { id: "d", codigo: "PRD4", descricao: "SELADORA INCOLOR GL", account: "oben", estoque: 5 };
  const cat = [a, b, c, d];
  const conhecido = new Map(cat.map((x) => [x.id, x]));
  const r = exigirCodigoExato([{ product_id: "a", quantity: 1 }, { product_id: "c", quantity: 1 }], cat, conhecido, new Set(), indicePorCodigo(cat), grupos());
  const porGrupo = new Map<string, string[]>();
  for (const s of r.sugestoes) porGrupo.set(s.grupo!, [...(porGrupo.get(s.grupo!) ?? []), s.product_id].sort());
  assertEquals([...porGrupo.values()].sort(), [["a", "b"], ["c", "d"]]);
});

Deno.test("Codex r2 #4: PRD duplicado entre contas, sem irmão detectado, não entra pelo código", () => {
  const lixa: CandidatoCatalogo = { id: "lx", codigo: "PRD03206", descricao: "FOLHA DE LIXA CA331 P120", account: "colacor", estoque: 5 };
  const base: CandidatoCatalogo = { id: "bs", codigo: "PRD03206", descricao: "BASE POLIESTER ALUMINIO", account: "oben", estoque: 5 };
  const cat = [lixa, base];
  const r = exigirCodigoExato([{ product_id: "bs", quantity: 2 }], cat, new Map(cat.map((c) => [c.id, c])), codigosNaEvidencia(["2 folhas de lixa PRD03206"]), indicePorCodigo(cat), grupos());
  assertEquals(r.mantidos, []);
});

Deno.test("Codex r2 #2: número puro da descrição ('900 ML') não é código do SKU; o código do Omie é", () => {
  const c = codigosDoSku({ codigo: "PRD00900", descricao: "THINNER DR.4403LT 900 ML" });
  assertEquals(c.has("900"), false);
  assertEquals(c.has("dr4403lt"), true);
  assertEquals(c.has("prd00900"), true);
});

Deno.test("P0-1: dois itens ambíguos saem em grupos DIFERENTES (o front não funde pedidos distintos)", () => {
  const r = exigirCodigoExato([{ product_id: "lt-o", quantity: 1 }, { product_id: "fo5", quantity: 1 }], TODOS, CONHECIDO, new Set(), indicePorCodigo(TODOS), grupos());
  const porProduto = new Map(r.sugestoes.map((s) => [s.product_id, s.grupo]));
  assertEquals(porProduto.get("lt-o") !== porProduto.get("fo5"), true);
});

Deno.test("Codex r2 #7: observações 'A B' × 'A\\nB' são diferentes — nem espaço é ruído", () => {
  const { unicos, sugestoes } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 2, notes: "A B" },
    { product_id: "lt-c", quantity: 2, notes: "A\nB" },
  ], catalogo, grupos());
  assertEquals(unicos, []);
  assertEquals(sugestoes.length, 2);
});

Deno.test("colapso (#4413 PR 3): mesmo SKU com OBSERVAÇÕES diferentes ('azul' × 'verde') não funde", () => {
  const { unicos, sugestoes } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 2, notes: "azul" },
    { product_id: "lt-c", quantity: 2, notes: "verde" },
  ], catalogo, grupos());
  assertEquals(unicos, []);
  assertEquals(sugestoes.length, 2);
  assertEquals(sugestoes[0].grupo !== sugestoes[1].grupo, true, "cada linha é um pedido; revisar uma não some com a outra");
});

Deno.test("#4413 P0-5: normalizarCodigo de não-string é vazio — sem 500 e sem coerção para substring", () => {
  assertEquals(normalizarCodigo(4403 as unknown as string), "");
  assertEquals(normalizarCodigo({ codigo: "x" } as unknown as string), "");
  assertEquals(normalizarCodigo("FO5.6717"), "fo56717");
});

// ─────────────── Codex r1 do PR 3: os contraexemplos viram teste ───────────────

const exigir = (itens: Array<{ product_id: string; quantity?: number; descricao?: string }>, cat: CandidatoCatalogo[], texto: string | null) =>
  exigirCodigoExato(itens, cat, new Map(cat.map((c) => [c.id, c])), texto === null ? null : codigosNaEvidencia([texto]), indicePorCodigo(cat), grupos());

Deno.test("r1: medida da descrição não é código — '18L de thinner' não escolhe a lata", () => {
  const lt = { id: "lt", codigo: "PRD1", descricao: "THINNER DR.4403LT 18L", account: "oben" };
  const gl = { id: "gl", codigo: "PRD2", descricao: "THINNER DR.4403GL", account: "oben" };
  assertEquals(codigosDoSku(lt).has("18l"), false);
  assertEquals(exigir([{ product_id: "lt", quantity: 5 }], [lt, gl], "Preciso de 18L de thinner 4403 em cinco galões").mantidos, []);
});

Deno.test("r1: o código tem de ser ÚNICO no catálogo inteiro — PRD03206 é lixa numa conta e base na outra", () => {
  const lixa = { id: "lx", codigo: "PRD03206", descricao: "FOLHA DE LIXA CA331 P120", account: "colacor" };
  const base = { id: "bs", codigo: "PRD03206", descricao: "BASE POLIESTER FORD 2007", account: "oben" };
  const base2 = { id: "b2", codigo: "PRD09999", descricao: "BASE POLIESTER FORD 2007 B", account: "oben" };
  assertEquals(exigir([{ product_id: "bs", quantity: 2 }], [lixa, base, base2], "2 folhas de lixa PRD03206").mantidos, []);
});

Deno.test("r1: TODO número de 4+ dígitos define irmão, não só o 1º ('THINNER 2025 DR.4403LT')", () => {
  const lt = { id: "lt", codigo: "PRD1", descricao: "THINNER 2025 DR.4403LT", account: "oben" };
  const gl = { id: "gl", codigo: "PRD2", descricao: "SOLVENTE DR.4403GL", account: "oben" };
  assertEquals(exigir([{ product_id: "lt", quantity: 2 }], [lt, gl], "2 galões de thinner 4403").mantidos, []);
});

Deno.test("r1: sem número, a descrição que só muda na última palavra é irmã ('SELADORA LT' × 'SELADORA GL')", () => {
  const lt = { id: "lt", codigo: "PRD1", descricao: "SELADORA INCOLOR LT", account: "oben" };
  const gl = { id: "gl", codigo: "PRD2", descricao: "SELADORA INCOLOR GL", account: "oben" };
  assertEquals(exigir([{ product_id: "lt", quantity: 2 }], [lt, gl], "2 galões de seladora").mantidos, []);
});

Deno.test("r1 (P1): cada linha com o SEU código exato fica — LT e GL no mesmo pedido", () => {
  const r = exigir([{ product_id: "lt-o", quantity: 1 }, { product_id: "gl-o", quantity: 3 }], TODOS, "1 DR.4403LT e 3 DR.4403GL");
  assertEquals(r.mantidos.map((m) => m.product_id), ["lt-o", "gl-o"]);
});

Deno.test("r1: texto + foto (evidência nula) — família sempre para o vendedor, mesmo com o código no texto", () => {
  assertEquals(exigir([{ product_id: "lt-o", quantity: 2 }], TODOS, null).mantidos, []);
});

Deno.test("r1: observação comparada sem tirar acento nem caixa ('Avó' × 'Avô' são pedidos distintos) e levada à sugestão", () => {
  const { unicos, sugestoes } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 2, notes: "Etiqueta Avó" },
    { product_id: "lt-c", quantity: 2, notes: "Etiqueta Avô" },
  ], catalogo, grupos());
  assertEquals(unicos, []);
  assertEquals(sugestoes.map((x) => x.notes), ["Etiqueta Avó", "Etiqueta Avô"]);
});

Deno.test("#4413 P0-5: normalizarCodigo de não-string é vazio — sem 500 e sem coerção para substring", () => {
  assertEquals(normalizarCodigo(4403 as unknown as string), "");
  assertEquals(normalizarCodigo({ codigo: "x" } as unknown as string), "");
  assertEquals(normalizarCodigo("FO5.6717"), "fo56717");
});
