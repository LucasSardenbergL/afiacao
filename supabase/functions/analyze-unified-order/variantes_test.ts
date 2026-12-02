// Testa o CÓDIGO REAL de variantes.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/analyze-unified-order/
//
// Foco (PR 3.1): uma variante por item (o par Oben/Colacor não duplica), ambíguo fica para o
// vendedor (resgate e embalagem só escolhem com UM candidato) e nada some sem motivo.
import {
  type CandidatoCatalogo,
  colapsarMesmoCodigo,
  embalagensPedidas,
  embalagensPedidasPara,
  filtrarParaResgate,
  irmasDeEmbalagem,
  MAX_CANDIDATOS_AMBIGUOS,
  representantesPorCodigo,
  resolverCandidatos,
  resolverEmbalagens,
  sufixoDeEmbalagem,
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
  ], cat);
  assertEquals(unicos.map((u) => u.product_id), ["folha", "base"]);
  assertEquals(sugestoes, []);
});

Deno.test("resolverCandidatos: lista vazia é nenhum", () => {
  assertEquals(resolverCandidatos([], 1).tipo, "nenhum");
});

// ─────────────────────────────── filtro do resgate ───────────────────────────────

Deno.test("filtrarParaResgate: a embalagem pedida é filtro DURO — sem candidato com ela, nada é resgatado", () => {
  assertEquals(filtrarParaResgate([LT_OBEN, L5_OBEN], "DR", "BH"), []);
  assertEquals(filtrarParaResgate([LT_OBEN, L5_OBEN], "DR", "L5").map((c) => c.id), ["l5-o"]);
});

Deno.test("filtrarParaResgate: o prefixo é brando — não zera a lista quando não casa nenhum", () => {
  assertEquals(filtrarParaResgate([LT_OBEN, L5_OBEN], "FO", null).map((c) => c.id), ["lt-o", "l5-o"]);
});

// ─────────────────────────────── sugestões de ambíguo ───────────────────────────────

Deno.test("sugestoesDeAmbiguo: carrega quantidade e marca de inferida, e respeita o teto", () => {
  const muitos = Array.from({ length: 10 }, (_, i) => ({ ...LT_OBEN, id: `x${i}`, codigo: `C${i}` }));
  const s = sugestoesDeAmbiguo({ descricao: "thinner", quantity: 3, quantidade_inferida: false }, muitos, "motivo");
  assertEquals(s.length, MAX_CANDIDATOS_AMBIGUOS);
  assertEquals(s[0].quantity, 3);
  assertEquals(s[0].quantidade_inferida, false);
  assertEquals(s[0].reason, "motivo");
});

// ─────────────────────────────── colapsar mesmo código ───────────────────────────────

Deno.test("colapsarMesmoCodigo: a IA devolve Oben E Colacor do mesmo item — sai UM (o 'adicionar tudo' não duplica)", () => {
  const { unicos, sugestoes } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 10, quantidade_inferida: false, account: "oben" },
    { product_id: "lt-c", quantity: 10, quantidade_inferida: false, account: "colacor" },
  ], catalogo);
  assertEquals(unicos.length, 1);
  assertEquals(unicos[0].product_id, "lt-c", "a conta é a que cobre as 10, não a primeira listada");
  assertEquals(unicos[0].account, "colacor");
  assertEquals(sugestoes, []);
});

Deno.test("colapsarMesmoCodigo: a marca de inferida não se perde no colapso", () => {
  const { unicos } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 1, quantidade_inferida: false },
    { product_id: "lt-c", quantity: 1, quantidade_inferida: true },
  ], catalogo);
  assertEquals(unicos[0].quantidade_inferida, true);
});

Deno.test("colapsarMesmoCodigo: mesmo código com quantidades DIFERENTES vira sugestão (o vendedor decide)", () => {
  const { unicos, sugestoes } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 2 },
    { product_id: "lt-c", quantity: 5 },
  ], catalogo);
  assertEquals(unicos, []);
  assertEquals(sugestoes.map((s) => s.quantity), [2, 5]);
});

Deno.test("colapsarMesmoCodigo: códigos distintos e item fora do catálogo passam intactos, na ordem", () => {
  const { unicos } = colapsarMesmoCodigo([
    { product_id: "lt-o", quantity: 1 },
    { product_id: "fantasma", quantity: 1 },
    { product_id: "l5-o", quantity: 1 },
  ], catalogo);
  assertEquals(unicos.map((u) => u.product_id), ["lt-o", "fantasma", "l5-o"]);
});

// ─────────────────────────────── embalagens ───────────────────────────────

Deno.test("embalagensPedidas: lê a tabela de embalagem do prompt", () => {
  assertEquals([...embalagensPedidas("3 latas de 4403")], ["LT"]);
  assertEquals([...embalagensPedidas("4403 5L")], ["L5"]);
  assertEquals([...embalagensPedidas("um galão de 4403")], ["GL"]);
  assertEquals([...embalagensPedidas("4403")], []);
  assertEquals([...embalagensPedidas("15L de 4403")], [], "15L não é 5L");
});

Deno.test("resolverEmbalagens: sem pista no texto, duas embalagens viram SUGESTÃO — nenhuma entra sozinha", () => {
  const { mantidos, sugestoes } = resolverEmbalagens([
    { product_id: "lt-o", quantity: 1 },
    { product_id: "l5-o", quantity: 1 },
  ], catalogo, "2 thinner 4403");
  assertEquals(mantidos, []);
  assertEquals(resolverEmbalagens([{ product_id: "lt-o" }, { product_id: "l5-o" }], catalogo, "4403").ambiguos, 1);
  assertEquals(sugestoes.map((s) => s.product_id), ["lt-o", "l5-o"]);
});

Deno.test("resolverEmbalagens: a pista explícita fica com UMA, e a outra vira sugestão com motivo", () => {
  const { mantidos, sugestoes } = resolverEmbalagens([
    { product_id: "lt-o", quantity: 1 },
    { product_id: "l5-o", quantity: 1 },
  ], catalogo, "2 thinner 4403 5L");
  assertEquals(mantidos.map((m) => m.product_id), ["l5-o"]);
  assertEquals(resolverEmbalagens([{ product_id: "lt-o" }, { product_id: "l5-o" }], catalogo, "4403 5L").ambiguos, 0);
  assertEquals(sugestoes.map((s) => s.product_id), ["lt-o"]);
});

Deno.test("resolverEmbalagens: pistas para duas embalagens do grupo = ambíguo (não escolhe a 1ª)", () => {
  const { mantidos } = resolverEmbalagens([
    { product_id: "lt-o", quantity: 1 },
    { product_id: "gl-o", quantity: 1 },
  ], catalogo, "4403 lata ou galão");
  assertEquals(mantidos, []);
});

Deno.test("resolverEmbalagens: item sozinho no grupo passa intacto", () => {
  const { mantidos, sugestoes } = resolverEmbalagens([{ product_id: "lt-o", quantity: 1 }], catalogo, "4403");
  assertEquals(mantidos.map((m) => m.product_id), ["lt-o"]);
  assertEquals(sugestoes, []);
});

Deno.test("resolverEmbalagens: mesmo número e MESMO sufixo com códigos distintos são linhas diferentes — os dois ficam", () => {
  const { mantidos, sugestoes, ambiguos } = resolverEmbalagens([
    { product_id: "fo5", quantity: 2 },
    { product_id: "fo10", quantity: 3 },
  ], catalogo, "2 baldes FO5.6717 e 3 baldes FO10.6717");
  assertEquals(mantidos.map((m) => m.product_id), ["fo5", "fo10"]);
  assertEquals(sugestoes, []);
  assertEquals(ambiguos, 0);
});

Deno.test("resolverEmbalagens: a pista mantém TODAS as linhas da embalagem pedida", () => {
  const { mantidos, sugestoes } = resolverEmbalagens([
    { product_id: "fo5", quantity: 1 },
    { product_id: "fo10", quantity: 1 },
    { product_id: "lt-6717", quantity: 1 },
  ], new Map([...catalogo, ["lt-6717", { id: "lt-6717", codigo: "FO5.6717.00LT", descricao: "VERNIZ PU FOSCO FO5.6717.00LT", account: "oben" }]]), "balde de 6717");
  assertEquals(mantidos.map((m) => m.product_id), ["fo5", "fo10"]);
  assertEquals(sugestoes.map((s) => s.product_id), ["lt-6717"]);
});

// ─────────────── Revisão do Codex na Frente 3 (2026-12-02) ───────────────

Deno.test("Codex P0: duas cores da MESMA base com a mesma quantidade não somem nem colapsam", () => {
  const cat = new Map([[LT_OBEN.id, LT_OBEN]]);
  const azul = { product_id: "lt-o", codigo: "DR.4403LT", quantity: 2, quantidade_inferida: false, notes: "cor azul" };
  const verde = { ...azul, notes: "cor verde" };
  const r = colapsarMesmoCodigo([azul, verde], cat);
  // r2: observação diferente não prova duas linhas ("urgente" numa só variante) nem uma: as duas viram
  // sugestão, cada uma no PRÓPRIO grupo e com a própria observação — nada some, nada dobra.
  assertEquals(r.unicos, [], "não pode colapsar nem duplicar em silêncio");
  assertEquals(r.sugestoes.map((s) => s.notes), ["cor azul", "cor verde"], "a observação viaja com a sugestão");
  assertEquals(new Set(r.sugestoes.map((s) => s.grupo)).size, 2, "cada cor é o seu grupo");
  // Controle: a MESMA observação (a IA repetindo) ainda colapsa.
  const r2 = colapsarMesmoCodigo([azul, { ...azul }], cat);
  assertEquals(r2.unicos.length, 1, "controle: repetição idêntica tinha de colapsar");
});

Deno.test("Codex P0: a pista de embalagem de OUTRO item não escolhe a embalagem deste", () => {
  assertEquals([...embalagensPedidasPara("2 de 4403 e 1 lata de 6975", "4403")], [], "a 'lata' é do 6975");
  assertEquals([...embalagensPedidasPara("2 de 4403 e 1 lata de 6975", "6975")], ["LT"], "controle: a lata do 6975");
  assertEquals([...embalagensPedidasPara("2 thinner 4403L5", "4403")], ["L5"], "o sufixo colado ao código é pista");
  const itens = [
    { product_id: "lt-o", codigo: "DR.4403LT", quantity: 2, quantidade_inferida: false },
    { product_id: "l5-o", codigo: "DR.4403L5", quantity: 2, quantidade_inferida: false },
  ];
  const r = resolverEmbalagens(itens, catalogo, "2 de 4403 e 1 lata de 6975");
  assertEquals(r.mantidos, [], "nenhuma embalagem do 4403 podia ser confirmada");
  assertEquals(r.ambiguos, 1, "o 4403 é ambíguo");
});

Deno.test("Codex P0: irmasDeEmbalagem acha as outras embalagens do MESMO produto, uma por sufixo", () => {
  const irmas = irmasDeEmbalagem(LT_OBEN, [LT_OBEN, LT_COLA, L5_OBEN, GL_OBEN, FO5_BH]);
  assertEquals(irmas.map((i) => i.id), ["l5-o", "gl-o"], "LT da outra conta não é outra embalagem; FO não é irmã");
});

// ─────────────── Revisão do Codex, rodada 2 ───────────────

Deno.test("Codex r2: o sufixo é o da EMBALAGEM, não duas letras dentro de palavra", () => {
  assertEquals(sufixoDeEmbalagem("ESMALTE PU 4403QT"), "QT", "ESMALTE não é LT");
  assertEquals(sufixoDeEmbalagem("VERNIZ PU FOSCO FO5.6717.00BH"), "BH");
  const esmalte: CandidatoCatalogo = { id: "e-qt", codigo: "X", descricao: "ESMALTE PU 4403QT", account: "oben", estoque: 1 };
  assertEquals(filtrarParaResgate([esmalte], null, "LT"), [], "pediram LT: a QT não pode ser resgatada");
});

Deno.test("Codex r2: a pista que CONTRADIZ a embalagem da IA tira o item, mesmo sem irmã reconhecida", () => {
  const bd: CandidatoCatalogo = { id: "bd", codigo: "FL.6269.02BD", descricao: "PRIMER PU BRANCO FL.6269.02BD", account: "oben", estoque: 3 };
  const gl: CandidatoCatalogo = { id: "gl", codigo: "FL.6269.02GL", descricao: "PRIMER PU FL.6269.02GL", account: "oben", estoque: 3 };
  const cat = new Map([[bd.id, bd], [gl.id, gl]]);
  const r = resolverEmbalagens([{ product_id: "gl", quantity: 1 }], cat, "1 balde de primer 6269", { catalogoCompleto: [bd, gl] });
  assertEquals(r.mantidos, [], "pediram balde (BD), veio GL");
  assertEquals(r.sugestoes.map((s) => s.product_id), ["gl"], "o GL vira sugestão, com o motivo");
  // Controle: sem pista, sem foto e sem irmã reconhecida, o GL fica.
  assertEquals(resolverEmbalagens([{ product_id: "gl", quantity: 1 }], cat, "1 primer 6269", { catalogoCompleto: [bd, gl] }).mantidos.length, 1);
});

Deno.test("Codex r2: '/' separa itens e a vírgula decimal não ('3,6L' é galão)", () => {
  assertEquals([...embalagensPedidasPara("2 de 4403 / 1 lata de 6975", "4403")], [], "a lata é do 6975");
  assertEquals([...embalagensPedidasPara("2 thinner 4403 de 3,6L", "4403")], ["GL"], "3,6L é galão");
  assertEquals([...embalagensPedidasPara("2 FO10.6717.00BH", "6717")], ["BH"], "código com .00 colado ao sufixo");
});

Deno.test("Codex r2: o código EXATO escrito pelo vendedor diz a embalagem (a rede da regra 27 não o rebaixa)", () => {
  const cat = new Map([LT_OBEN, L5_OBEN].map((c) => [c.id, c]));
  const r = resolverEmbalagens([{ product_id: "l5-o", quantity: 2 }], cat, "2 DR.4403L5", { catalogoCompleto: [LT_OBEN, L5_OBEN] });
  assertEquals(r.mantidos.map((m) => m.product_id), ["l5-o"]);
  // O código do CATÁLOGO (PRD…) não carrega o número nem o sufixo: só a regra do código exato o salva.
  const l5prd: CandidatoCatalogo = { ...L5_OBEN, id: "l5-prd", codigo: "PRD00325" };
  const catPrd = new Map([[LT_OBEN.id, LT_OBEN], [l5prd.id, l5prd]]);
  const rPrd = resolverEmbalagens([{ product_id: "l5-prd", quantity: 2 }], catPrd, "2 PRD00325", { catalogoCompleto: [LT_OBEN, l5prd] });
  assertEquals(rPrd.mantidos.map((m) => m.product_id), ["l5-prd"], "o código exato escrito é pista");
  const r2 = resolverEmbalagens([{ product_id: "l5-o", quantity: 2 }], cat, "2 thinner", { catalogoCompleto: [LT_OBEN, L5_OBEN] });
  assertEquals(r2.mantidos, [], "controle: sem código nem pista, a rede rebaixa");
});

Deno.test("Codex r2: as irmãs vêm uma por (embalagem, conta) — a conta com estoque não some", () => {
  const l5c: CandidatoCatalogo = { id: "l5-c", codigo: "DR.4403L5", descricao: "THINNER DR.4403L5", account: "colacor", estoque: 0 };
  assertEquals(irmasDeEmbalagem(LT_OBEN, [l5c, L5_OBEN]).map((i) => i.id), ["l5-c", "l5-o"]);
});

// ─────────────── Revisão do Codex, rodada 3 ───────────────

const CAT_LT_L5 = new Map([LT_OBEN, L5_OBEN].map((c) => [c.id, c]));
const COMPLETO = [LT_OBEN, L5_OBEN];

Deno.test("Codex r3: duas pistas ('latas de 5 litros') não confirmam nenhuma embalagem", () => {
  const r = resolverEmbalagens([{ product_id: "lt-o", quantity: 2 }], CAT_LT_L5, "2 latas de 5 litros de thinner 4403", { catalogoCompleto: COMPLETO });
  assertEquals(r.mantidos, [], "LT confirmada com '5 litros' no texto");
  // Controle: só 'lata' confirma a LT.
  assertEquals(resolverEmbalagens([{ product_id: "lt-o", quantity: 2 }], CAT_LT_L5, "2 latas de thinner 4403", { catalogoCompleto: COMPLETO }).mantidos.length, 1);
});

Deno.test("Codex r3: '0,5L' não é a lata de 5 litros; '14403' não é o 4403", () => {
  assertEquals([...embalagensPedidasPara("2 thinner 4403 em frasco de 0,5L", "4403")], []);
  assertEquals([...embalagensPedidasPara("2 thinner 4403 5L", "4403")], ["L5"], "controle");
  assertEquals([...embalagensPedidasPara("2 thinner 4403 / 1 lata do produto 14403", "4403")], [], "a lata é do 14403");
});

Deno.test("Codex r3: sufixo separado por espaço ('DR.4403 LT') ainda é embalagem e é validado", () => {
  assertEquals(sufixoDeEmbalagem("THINNER DR.4403 LT"), "LT");
  const ltEsp: CandidatoCatalogo = { ...LT_OBEN, id: "lt-esp", descricao: "THINNER DR.4403 LT" };
  const r = resolverEmbalagens([{ product_id: "lt-esp", quantity: 2 }], new Map([[ltEsp.id, ltEsp]]), "2 thinner 4403 de 5 litros", { catalogoCompleto: [ltEsp, L5_OBEN] });
  assertEquals(r.mantidos, [], "pediram 5 litros, veio a LT");
});

Deno.test("Codex r3: código PARCIAL não é o código exato (token inteiro)", () => {
  const l5prd: CandidatoCatalogo = { ...L5_OBEN, id: "l5-prd", codigo: "PRD00325" };
  const r = resolverEmbalagens([{ product_id: "l5-prd", quantity: 2 }], new Map([[l5prd.id, l5prd]]), "2 thinner PRD003250", { catalogoCompleto: [LT_OBEN, l5prd] });
  assertEquals(r.mantidos, [], "PRD003250 confirmou PRD00325");
});

Deno.test("Codex r3: duas embalagens pedidas são DOIS itens — um grupo por item, cada um com as alternativas", () => {
  const r = resolverEmbalagens([
    { product_id: "lt-o", quantity: 2 },
    { product_id: "l5-o", quantity: 1 },
  ], CAT_LT_L5, "2 latas de 4403 / 1 thinner 4403 de 5 litros", { catalogoCompleto: COMPLETO });
  const grupos = new Map<string, number[]>();
  for (const s of r.sugestoes) grupos.set(s.grupo, [...(grupos.get(s.grupo) ?? []), s.quantity as number]);
  assertEquals(grupos.size, 2, "revisar um item não pode apagar o outro");
  assertEquals([...grupos.values()].map((q) => [...new Set(q)]), [[2], [1]], "cada grupo leva a quantidade do próprio item");
});

Deno.test("Codex r3: o código exato escrito desempata quando a IA devolve as duas embalagens", () => {
  const l5prd: CandidatoCatalogo = { ...L5_OBEN, id: "l5-prd", codigo: "PRD00325" };
  const cat = new Map([[LT_OBEN.id, LT_OBEN], [l5prd.id, l5prd]]);
  const r = resolverEmbalagens([{ product_id: "lt-o", quantity: 2 }, { product_id: "l5-prd", quantity: 2 }], cat, "2 thinner PRD00325", { catalogoCompleto: [LT_OBEN, l5prd] });
  assertEquals(r.mantidos.map((m) => m.product_id), ["l5-prd"]);
});
