// Testa o CÓDIGO REAL de busca-candidatos.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/analyze-unified-order/
//
// Foco (PR 3.3): (1) o produto pedido é achado em QUALQUER posição do catálogo — o "150 primeiros"
// da v1.16 não volta; (2) TODOS os termos do texto são buscados — o corte de 5 não volta; (3) a
// ordem entre candidatos de um termo é a do CONTEXTO do pedido (eixo da decisão), não a do catálogo;
// (4) o mesmo código na outra empresa vem junto (a escolha de conta precisa do par).
import {
  buscarCandidatosPorTexto,
  indexarCatalogo,
  ocorrenciasDoTexto,
  pontuarTermo,
  TOP_K_POR_TERMO,
} from "./busca-candidatos.ts";
import type { ProdutoCatalogoMinimo } from "./transcricao.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`${msg ?? "assertEquals"}: ${ja} !== ${jb}`);
}

function produto(n: number, descricao: string, codigo = `P${n}`, account = "oben"): ProdutoCatalogoMinimo {
  return { id: `id-${String(n).padStart(5, "0")}`, codigo, descricao, account, valor_unitario: null, estoque: null };
}

/** Catálogo grande, com ruído NA FRENTE: o produto certo mora bem depois do 150º. */
function catalogoComAlvoNoFim(alvo: ProdutoCatalogoMinimo, tamanho = 3_300): ProdutoCatalogoMinimo[] {
  const c: ProdutoCatalogoMinimo[] = [];
  for (let i = 0; i < tamanho; i++) c.push(produto(i, `ITEM GENERICO ${i}`));
  c.push(alvo);
  return c;
}

const ids = (ps: readonly ProdutoCatalogoMinimo[]) => ps.map((p) => p.id);

Deno.test("acha o produto pedido FORA dos 150 primeiros do catálogo (o corte da v1.16)", () => {
  const alvo = produto(99_001, "SELADORA NITRO BRILHANTE 3,6L", "SN.3600");
  const catalogo = catalogoComAlvoNoFim(alvo);
  // Controle: o alvo está MESMO fora dos 150 primeiros — sem isto o teste passaria pelo motivo errado.
  assertEquals(catalogo.slice(0, 150).some((p) => p.id === alvo.id), false, "controle do corte");
  const r = buscarCandidatosPorTexto("2 seladora nitro", catalogo);
  assertEquals(ids(r.candidatos).includes(alvo.id), true, "o alvo não veio");
});

Deno.test("com MAIS de 5 termos, todos são buscados (o 6º, 7º e 8º também)", () => {
  const catalogo = [
    produto(1, "THINNER 5000 900ML"), produto(2, "LIXA FERRO GRAO 120"), produto(3, "COLA CONTATO 750G"),
    produto(4, "DISCO CORTE 115MM"), produto(5, "BROCA ACO RAPIDO 8MM"), produto(6, "FITA CREPE 48MM"),
    produto(7, "MASSA PLASTICA 400G"), produto(8, "VERNIZ MARITIMO 3,6L"),
  ];
  const texto = "thinner lixa cola disco broca fita massa verniz";
  // Controle: a v1.16 cortava em 5 termos — verniz é o 8º.
  assertEquals(texto.split(" ").slice(0, 5).includes("verniz"), false, "controle do corte de 5");
  const r = buscarCandidatosPorTexto(texto, catalogo);
  assertEquals(r.ocorrencias, 8);
  assertEquals(ids(r.candidatos).sort(), ids(catalogo).sort());
});

Deno.test("o vizinho decide a ordem: 'lixa 120' traz a lixa 120 mesmo com 30 lixas antes dela", () => {
  // O alvo é o ÚLTIMO na ordem alfabética ("ZEBRA"): só o contexto ("120") o tira de lá. Com o alvo
  // alfabeticamente primeiro, o desempate o poria na frente e o teste passaria sem o contexto (falsificado).
  const catalogo: ProdutoCatalogoMinimo[] = [];
  for (let g = 0; g < 30; g++) catalogo.push(produto(g, `LIXA ACME GRAO ${200 + g * 10}`));
  const alvo = produto(500, "LIXA ZEBRA GRAO 120");
  catalogo.push(alvo);
  // Controle: sem a pista "120", o alvo NÃO lidera (o desempate o põe no fim).
  assertEquals(buscarCandidatosPorTexto("10 lixa", catalogo, 3).candidatos.some((p) => p.id === alvo.id), false, "controle");
  const r = buscarCandidatosPorTexto("10 lixa 120", catalogo, 3);
  assertEquals(r.candidatos[0].id, alvo.id, "a lixa 120 tem de liderar");
});

Deno.test("o contexto NÃO atravessa a vírgula: cada trecho é um item", () => {
  const ocs = ocorrenciasDoTexto("lixa 120, verniz fosco");
  const lixa = ocs.find((o) => o.termo === "lixa");
  assertEquals(lixa?.contexto, ["lixa", "120"]);
});

Deno.test("código com pontuação diferente casa: 'FO56717' ↔ 'FO05.6717' (o que os ilike da v1.16 tentavam)", () => {
  const alvo = produto(7, "SELADORA FO05.6717 BH", "FO05.6717BH");
  const catalogo = [...catalogoComAlvoNoFim(alvo, 500)];
  const r = buscarCandidatosPorTexto("3 FO56717", catalogo);
  assertEquals(ids(r.candidatos).includes(alvo.id), true);
  const [ix] = indexarCatalogo([alvo]);
  assertEquals(pontuarTermo("fo56717", ix) > 0, true, "prefixo + 4 últimos");
});

Deno.test("o mesmo código na OUTRA empresa vem junto, mesmo além do top-K", () => {
  const catalogo: ProdutoCatalogoMinimo[] = [];
  for (let i = 0; i < 20; i++) catalogo.push(produto(i, `PRIMER UNIVERSAL ${i}`, `PU${i}`, "oben"));
  const par = produto(999, "ZZ PRIMER UNIVERSAL 0 (COLACOR)", "PU0", "colacor");
  catalogo.push(par);
  const r = buscarCandidatosPorTexto("primer universal 0", catalogo, 1);
  const veio = ids(r.candidatos);
  assertEquals(veio.includes("id-00000"), true, "o oben");
  assertEquals(veio.includes(par.id), true, "o par colacor");
});

Deno.test("texto sem termo útil não inventa candidato; termo sem produto conta como sem candidato", () => {
  const catalogo = [produto(1, "THINNER 5000")];
  assertEquals(buscarCandidatosPorTexto("de a o", catalogo).candidatos, []);
  const r = buscarCandidatosPorTexto("thinner xyzw", catalogo);
  assertEquals(ids(r.candidatos), ["id-00001"]);
  assertEquals(r.semCandidato, 1);
});

Deno.test("o teto é POR TERMO, não global: 40 itens distintos trazem 40 produtos", () => {
  const catalogo: ProdutoCatalogoMinimo[] = [];
  const linhas: string[] = [];
  for (let i = 0; i < 40; i++) {
    catalogo.push(produto(i, `PRODUTOX${i}Y ESPECIAL`));
    linhas.push(`1 produtox${i}y`);
  }
  const r = buscarCandidatosPorTexto(linhas.join("\n"), catalogo);
  assertEquals(r.candidatos.length, 40);
  assertEquals(TOP_K_POR_TERMO >= 8, true, "o top-K não pode encolher abaixo do do só-imagem");
});
