import { lerHistoricoPaginado } from "./historico.ts";

const fonte = (n: number, falhaNaPagina?: number, maxRows = Infinity) => {
  const linhas = Array.from({ length: n }, (_, i) => ({ id: i }));
  const pedidos: [number, number][] = [];
  const buscar = (de: number, ate: number) => {
    pedidos.push([de, ate]);
    if (falhaNaPagina !== undefined && pedidos.length - 1 === falhaNaPagina) return Promise.resolve({ data: null, error: { message: "timeout" } });
    return Promise.resolve({ data: linhas.slice(de, Math.min(ate + 1, de + maxRows)), error: null });
  };
  return { buscar, pedidos };
};
const igual = (a: unknown, b: unknown, m: string) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${m}: ${JSON.stringify(a)} ≠ ${JSON.stringify(b)}`); };
const lancaCom = async (f: () => Promise<unknown>, marca: string) => {
  try { await f(); } catch (e) { if (String(e).includes(marca)) return; throw new Error(`lançou outra coisa: ${e}`); }
  throw new Error(`não lançou (${marca})`);
};

Deno.test("1.5-B 7ª P2: histórico com exatamente 1.000 e 1.001 linhas é lido inteiro (antes: 'acima do teto' para sempre)", async () => {
  for (const n of [0, 999, 1000, 1001, 2500]) {
    const f = fonte(n);
    const r = await lerHistoricoPaginado<{ id: number }>(f.buscar);
    igual(r.length, n, `n=${n}`);
    igual(r.at(-1)?.id ?? null, n ? n - 1 : null, `n=${n}: última linha`);
  }
  const f = fonte(1000);
  await lerHistoricoPaginado(f.buscar);
  igual(f.pedidos, [[0, 999], [1000, 1999]], "página cheia exige a seguinte");
  const g = fonte(999);
  await lerHistoricoPaginado(g.buscar);
  igual(g.pedidos, [[0, 999], [999, 1998]], "página curta NÃO é o fim: só a vazia");
});

Deno.test("1.5-B 7ª P2: leitura incompleta continua LANÇANDO — erro numa página do meio, resposta sem linhas, teto de páginas", async () => {
  await lancaCom(() => lerHistoricoPaginado(fonte(2500, 1).buscar), "timeout");
  await lancaCom(() => lerHistoricoPaginado(() => Promise.resolve({ data: { x: 1 }, error: null })), "resposta sem linhas");
  await lancaCom(() => lerHistoricoPaginado(fonte(30).buscar, 10, 3), "acima do teto");
  igual((await lerHistoricoPaginado(fonte(29).buscar, 10, 4)).length, 29, "logo abaixo do teto lê tudo");
});

Deno.test("1.5-B 8ª P1.3: servidor com max-rows 500 (< página de 1.000) — 502 linhas são lidas inteiras, sem salto nem duplicata", async () => {
  const f = fonte(502, undefined, 500);
  const r = await lerHistoricoPaginado<{ id: number }>(f.buscar);
  igual(r.map((x) => x.id), Array.from({ length: 502 }, (_, i) => i), "todas, na ordem");
  igual(f.pedidos.map((p) => p[0]), [0, 500, 502], "avança pelo que veio");
});
