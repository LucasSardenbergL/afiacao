// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import {
  type DepsRefoto,
  type MovimentoOmie,
  REFOTO_MAX_PAGINAS,
  REFOTO_MAX_TITULOS,
  refotografarPagtoParcial,
} from "./refoto-pagto-parcial.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

type MovTeste = MovimentoOmie & { tag?: string };
const mov = (cod: number, tag = "x"): MovTeste => ({ detalhes: { nCodTitulo: cod }, tag });

/** Omie de mentira: `paginas[cod]` = lista de páginas (cada uma, lista de movimentos); além do fim = vazia. */
function omie(
  paginas: Record<number, MovTeste[][] | "null">,
  extra: Partial<DepsRefoto<MovTeste>> = {},
) {
  const gravados: Array<{ codigo: number; movimentos: MovTeste[] }> = [];
  const chamadas: string[] = [];
  const deps: DepsRefoto<MovTeste> = {
    listarPagina: (codigo, pagina) => {
      chamadas.push(`${codigo}:${pagina}`);
      const p = paginas[codigo];
      if (p === "null") return Promise.resolve(null);
      return Promise.resolve({ movimentos: p?.[pagina - 1] ?? [] });
    },
    gravar: (codigo, movimentos) => {
      gravados.push({ codigo, movimentos });
      return Promise.resolve(movimentos.length);
    },
    deveParar: () => false,
    ...extra,
  };
  return { deps, gravados, chamadas };
}

Deno.test("refoto: junta TODAS as páginas até a 1ª vazia e grava o título de uma vez", async () => {
  // O Omie com nCodTitulo devolve 1–2 movimentos por página e declara nTotPaginas errado: não se confia nele.
  const o = omie({ 10: [[mov(10, "titulo")], [mov(10, "baixa1"), mov(10, "baixa2")]] });
  const r = await refotografarPagtoParcial([10], o.deps);
  assertEquals(o.chamadas, ["10:1", "10:2", "10:3"], "lê até a página vazia");
  assertEquals(o.gravados.length, 1, "uma gravação por título");
  assertEquals(o.gravados[0].movimentos.map((m) => m.tag), ["titulo", "baixa1", "baixa2"], "tudo junto");
  assertEquals([r.pedidos, r.relidos, r.linhas], [1, 1, 3], "contagem");
});

Deno.test("refoto: Omie sem resposta NÃO grava nada do título (nem as páginas já lidas) e ENCERRA o passe", async () => {
  // Insistir com outro título dentro da trégua do Omie renova a trava (REDUNDANT → bloqueio): o resto fica adiado.
  const o = omie({ 20: [[mov(20)]], 21: [[mov(21)]], 22: [[mov(22)]] }, {
    listarPagina: (codigo, pagina) => {
      o.chamadas.push(`${codigo}:${pagina}`);
      if (codigo === 20 && pagina === 2) return Promise.resolve(null);
      return Promise.resolve({ movimentos: pagina === 1 ? [mov(codigo)] : [] });
    },
  });
  const r = await refotografarPagtoParcial([20, 21, 22], o.deps);
  assertEquals(o.gravados, [], "o 20 não grava parcial");
  assertEquals(o.chamadas, ["20:1", "20:2"], "nenhuma chamada depois da falha");
  assertEquals([r.falhas, r.relidos, r.adiados], [1, 0, 2], "contado: 21 e 22 adiados");
});

Deno.test("refoto: filtro ignorado (movimento de OUTRO título) → não grava o título", async () => {
  const o = omie({ 30: [[mov(30), mov(999)]] });
  const r = await refotografarPagtoParcial([30], o.deps);
  assertEquals(o.gravados, [], "nada gravado");
  assertEquals(r.filtro_ignorado, 1, "contado");
});

Deno.test("refoto: código como string do Omie conta como o mesmo título", async () => {
  const o = omie({ 31: [[{ detalhes: { nCodTitulo: "31" } }]] });
  const r = await refotografarPagtoParcial([31], o.deps);
  assertEquals([r.relidos, r.filtro_ignorado], [1, 0], "string numérica igual");
});

Deno.test("refoto: título sem movimento no Omie → nada gravado, contado (a foto velha degrada sozinha)", async () => {
  const o = omie({});
  const r = await refotografarPagtoParcial([40], o.deps);
  assertEquals(o.gravados, [], "nada gravado");
  assertEquals(r.sem_movimento, 1, "contado");
});

Deno.test("refoto: paginação além do teto → não grava (anti-runaway)", async () => {
  const sempre = Array.from({ length: REFOTO_MAX_PAGINAS + 5 }, () => [mov(50)]);
  const o = omie({ 50: sempre });
  const r = await refotografarPagtoParcial([50], o.deps);
  assertEquals(o.gravados, [], "nada gravado");
  assertEquals(r.paginas_demais, 1, "contado");
  assertEquals(o.chamadas.length, REFOTO_MAX_PAGINAS, "parou no teto");
});

Deno.test("refoto: gravação que lança vira falha contada e encerra o passe (nunca lança)", async () => {
  const o = omie({ 60: [[mov(60)]], 61: [[mov(61)]] }, {
    gravar: (codigo, movimentos) => codigo === 60 ? Promise.reject(new Error("upsert falhou")) : Promise.resolve(movimentos.length),
  });
  const r = await refotografarPagtoParcial([60, 61], o.deps);
  assertEquals([r.falhas, r.relidos, r.linhas, r.adiados], [1, 0, 0, 1], "60 falha, 61 adiado");
});

Deno.test("refoto: sem_movimento e filtro_ignorado NÃO encerram o passe (não são recusa do Omie)", async () => {
  const o = omie({ 81: [[mov(81), mov(999)]], 82: [[mov(82)]] });
  const r = await refotografarPagtoParcial([80, 81, 82], o.deps);
  assertEquals([r.sem_movimento, r.filtro_ignorado, r.relidos, r.adiados], [1, 1, 1, 0], "segue até o 82");
});

Deno.test("refoto: deveParar adia o resto (contado) — o próximo ciclo os seleciona de novo", async () => {
  let lidos = 0;
  const o = omie({ 70: [[mov(70)]], 71: [[mov(71)]], 72: [[mov(72)]] }, {
    gravar: (_c, m) => { lidos++; return Promise.resolve(m.length); },
    deveParar: () => lidos >= 1,
  });
  const r = await refotografarPagtoParcial([70, 71, 72], o.deps);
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
