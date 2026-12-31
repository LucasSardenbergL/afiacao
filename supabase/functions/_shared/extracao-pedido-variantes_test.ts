// Testa o CÓDIGO REAL de extracao-pedido-variantes.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/_shared/extracao-pedido-variantes_test.ts
//
// Foco (PR 3.1): uma variante por item (o par Oben/Colacor não duplica), ambíguo fica para o
// vendedor (resgate e embalagem só escolhem com UM candidato) e nada some sem motivo.
import {
  type CandidatoCatalogo,
  codigoCanonico,
  codigosDoSku,
  colapsarMesmoCodigo,
  filtrarParaResgate,
  MAX_CANDIDATOS_AMBIGUOS,
  normalizarCodigo,
  representantesPorCodigo,
  resolverCandidatos,
  sugestoesDeAmbiguo,
  tudoParaSugestao,
} from "./extracao-pedido-variantes.ts";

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
  const unicos = colapsarMesmoCodigo([
    { product_id: "folha", quantity: 10, quantidade_inferida: false, account: "colacor" },
    { product_id: "base", quantity: 10, quantidade_inferida: false, account: "oben" },
  ], cat);
  assertEquals(unicos.map((u) => u.product_id), ["folha", "base"]);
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
  const unicos = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 10, quantidade_inferida: false, account: "oben" },
    { product_id: "lt-c", quantity: 10, quantidade_inferida: false, account: "colacor" },
  ], catalogo);
  assertEquals(unicos.length, 1);
  assertEquals(unicos[0].product_id, "lt-c", "a conta é a que cobre as 10, não a primeira listada");
  assertEquals(unicos[0].account, "colacor");
});

Deno.test("colapsarMesmoCodigo: a marca de inferida não se perde no colapso", () => {
  const unicos = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 1, quantidade_inferida: false },
    { product_id: "lt-c", quantity: 1, quantidade_inferida: true },
  ], catalogo);
  assertEquals(unicos[0].quantidade_inferida, true);
});

Deno.test("colapsarMesmoCodigo: quantidade, observação ou texto da IA diferentes — as linhas ficam separadas", () => {
  const dif = (a: Record<string, unknown>, b: Record<string, unknown>) =>
    colapsarMesmoCodigo([{ product_id: "lt-o", quantity: 2, ...a }, { product_id: "lt-c", quantity: 2, ...b }], catalogo).length;
  assertEquals(dif({}, {}), 1, "controle: o par de contas, idêntico, funde");
  // Codex r6 #2: dois ids da MESMA conta com a mesma chave ("AB-12" e "AB12") não são o par de contas.
  const ab: CandidatoCatalogo[] = [
    { id: "ab1", codigo: "AB-12", descricao: "DISCO DE CORTE", account: "oben", estoque: 5 },
    { id: "ab2", codigo: "AB12", descricao: "DISCO DE CORTE", account: "oben", estoque: 5 },
  ];
  assertEquals(colapsarMesmoCodigo([{ product_id: "ab1", quantity: 2, descricao: "disco" }, { product_id: "ab2", quantity: 2, descricao: "disco" }], new Map(ab.map((c) => [c.id, c]))).length, 2, "mesma conta fundiu");
  // Codex r5 #2: o MESMO id repetido é outra linha ("2 DR.4403LT" e "mais 2 DR.4403LT").
  assertEquals(colapsarMesmoCodigo([{ product_id: "lt-o", quantity: 2 }, { product_id: "lt-o", quantity: 2 }], catalogo).length, 2, "mesmo id fundiu");
  assertEquals(dif({ quantity: 2 }, { quantity: 5 }), 2, "quantidade");
  assertEquals(dif({ notes: "azul" }, { notes: "verde" }), 2, "observação");
  assertEquals(dif({ notes: "A B" }, { notes: "A\nB" }), 2, "observação com espaço (Codex r2 #7)");
  assertEquals(dif({ notes: "Etiqueta Avó" }, { notes: "Etiqueta Avô" }), 2, "acento");
  assertEquals(dif({ descricao: "tinta preta" }, { descricao: "verniz incolor" }), 2, "descrição da IA (Codex r3 #5)");
  assertEquals(dif({ codigo: "PRD00010" }, { codigo: "PRD00011" }), 2, "código da IA (Codex r3 #5)");
  assertEquals(dif({ descricao: "disco 1,5 mm" }, { descricao: "disco 15 mm" }), 2, "texto cru, sem canonizar (Codex r4 #2)");
});

Deno.test("colapsarMesmoCodigo: códigos distintos e item fora do catálogo passam intactos, na ordem", () => {
  const unicos = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 1 },
    { product_id: "fantasma", quantity: 1 },
    { product_id: "l5-o", quantity: 1 },
  ], catalogo);
  assertEquals(unicos.map((u) => u.product_id), ["lt-o", "fantasma", "l5-o"]);
});

// ──────────────── #4413 PR 3: código exato, família e grupo (o vendedor escolhe) ────────────────

const LT_AZUL: CandidatoCatalogo = { id: "az", codigo: "PRD00901", descricao: "BASE PU AZUL BP.7710LT", account: "oben", estoque: 5 };
const LT_VERDE: CandidatoCatalogo = { id: "vd", codigo: "PRD00902", descricao: "BASE PU VERDE BP.7710LT", account: "oben", estoque: 5 };
const SOZINHO: CandidatoCatalogo = { id: "so", codigo: "PRD00950", descricao: "SELADORA SD.9911LT", account: "oben", estoque: 5 };
const TODOS = [LT_OBEN, LT_COLA, L5_OBEN, GL_OBEN, FO5_BH, FO10_BH, LT_AZUL, LT_VERDE, SOZINHO];

Deno.test("codigoCanonico/codigosDoSku: igualdade de TOKEN, nunca substring — 'DR' e '4403' não são DR.4403LT", () => {
  assertEquals(codigoCanonico("DR.4403LT"), "dr4403lt");
  assertEquals(codigoCanonico(4403), "", "não-string não vira código");
  const c = codigosDoSku(LT_OBEN);
  assertEquals(c.has("dr4403lt"), true);
  assertEquals(c.has("dr"), false);
  assertEquals(c.has("4403"), false);
  assertEquals(codigosDoSku({ codigo: "PRD1", descricao: "FOLHA DE LIXA CA331 P120" }).has("p120"), true);
});

function grupos() {
  let n = 0;
  return () => `g${++n}`;
}

// ─────────── #4413 PR 3 (decisão 12-03): todo produto vira sugestão, com os irmãos ───────────

const sug = (itens: Array<Record<string, unknown>>, cat = TODOS) =>
  tudoParaSugestao(itens, cat, new Map(cat.map((c) => [c.id, c])), grupos());

Deno.test("tudoParaSugestao: o produto da IA vem PRIMEIRO, os irmãos (embalagens) no mesmo grupo", () => {
  const r = sug([{ product_id: "lt-o", quantity: 2 }]);
  assertEquals(r[0].product_id, "lt-o");
  assertEquals(new Set(r.map((s) => s.product_id)), new Set(["lt-o", "l5-o", "gl-o"]), "o par lt-c não é irmão");
  assertEquals(new Set(r.map((s) => s.grupo)).size, 1);
  assertEquals(r.every((s) => s.quantity === 2), true);
});

Deno.test("tudoParaSugestao: produto SEM irmão também vira sugestão, sozinho (nem o código exato prova a linha)", () => {
  const r = sug([{ product_id: "so", quantity: 1, notes: "urgente" }]);
  assertEquals(r.map((s) => [s.product_id, s.notes]), [["so", "urgente"]]);
  assertEquals(/Confira produto e quantidade/.test(r[0].reason), true);
});

Deno.test("tudoParaSugestao: duas cores com o mesmo código de embalagem são irmãs", () => {
  assertEquals(sug([{ product_id: "az", quantity: 2 }]).map((s) => s.product_id), ["az", "vd"]);
});

Deno.test("tudoParaSugestao: cada linha no SEU grupo (o front não funde pedidos distintos)", () => {
  const r = sug([{ product_id: "lt-o", quantity: 2 }, { product_id: "lt-o", quantity: 3 }]);
  const g2 = r.filter((s) => s.quantity === 2).map((s) => s.grupo);
  const g3 = r.filter((s) => s.quantity === 3).map((s) => s.grupo);
  assertEquals(new Set(g2).size === 1 && new Set(g3).size === 1 && g2[0] !== g3[0], true);
});

Deno.test("tudoParaSugestao: irmão pelo SEGUNDO número de 4+ dígitos e pela descrição que só muda na última palavra", () => {
  const a: CandidatoCatalogo = { id: "a", codigo: "PRD1", descricao: "THINNER 2025 DR.4403LT", account: "oben", estoque: 5 };
  const b: CandidatoCatalogo = { id: "b", codigo: "PRD2", descricao: "THINNER DR.4403L5", account: "oben", estoque: 5 };
  const c: CandidatoCatalogo = { id: "c", codigo: "PRD3", descricao: "SELADORA INCOLOR LT", account: "oben", estoque: 5 };
  const d: CandidatoCatalogo = { id: "d", codigo: "PRD4", descricao: "SELADORA INCOLOR GL", account: "oben", estoque: 5 };
  const cat = [a, b, c, d];
  assertEquals(sug([{ product_id: "a", quantity: 1 }], cat).map((s) => s.product_id), ["a", "b"]);
  assertEquals(sug([{ product_id: "c", quantity: 1 }], cat).map((s) => s.product_id), ["c", "d"]);
});

Deno.test("tudoParaSugestao: item sem produto do catálogo vira sugestão SEM SKU, com a observação", () => {
  const r = sug([{ product_id: "fantasma", descricao: "escova especial", quantity: 1, notes: "etiqueta azul" }]);
  assertEquals(r.map((s) => [s.product_id, s.descricao, s.notes]), [["", "escova especial", "etiqueta azul"]]);
});

Deno.test("tudoParaSugestao: teto de candidatos com aviso de corte", () => {
  const muitos = Array.from({ length: 9 }, (_, i) => ({ id: `t${i}`, codigo: `PRD${i}`, descricao: `TINTA 7777 COR${i}`, account: "oben", estoque: 1 }));
  const r = sug([{ product_id: "t0", quantity: 1 }], muitos);
  assertEquals(r.length, MAX_CANDIDATOS_AMBIGUOS);
  assertEquals(/busque pelo código/.test(r[0].reason), true);
});

Deno.test("codigosDoSku: número puro ('900 ML') e medida ('18L') não são código do SKU; o código do Omie é", () => {
  const c = codigosDoSku({ codigo: "PRD00900", descricao: "THINNER DR.4403LT 900 ML 18L" });
  assertEquals(c.has("900"), false);
  assertEquals(c.has("18l"), false);
  assertEquals(c.has("dr4403lt"), true);
  assertEquals(c.has("prd00900"), true);
});

Deno.test("#4413 P0-5: normalizarCodigo de não-string é vazio — sem 500 e sem coerção para substring", () => {
  assertEquals(normalizarCodigo(4403 as unknown as string), "");
  assertEquals(normalizarCodigo({ codigo: "x" } as unknown as string), "");
  assertEquals(normalizarCodigo("FO5.6717"), "fo56717");
});
