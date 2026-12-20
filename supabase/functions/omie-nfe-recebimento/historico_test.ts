import { lerHistoricoPaginado } from "./historico.ts";

const fonte = (n: number, falhaNaPagina?: number) => {
  const linhas = Array.from({ length: n }, (_, i) => ({ id: i }));
  const pedidos: [number, number][] = [];
  const buscar = (de: number, ate: number) => {
    pedidos.push([de, ate]);
    if (falhaNaPagina !== undefined && pedidos.length - 1 === falhaNaPagina) return Promise.resolve({ data: null, error: { message: "timeout" } });
    return Promise.resolve({ data: linhas.slice(de, ate + 1), error: null });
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
});

Deno.test("1.5-B 7ª P2: leitura incompleta continua LANÇANDO — erro numa página do meio, resposta sem linhas, teto de páginas", async () => {
  await lancaCom(() => lerHistoricoPaginado(fonte(2500, 1).buscar), "timeout");
  await lancaCom(() => lerHistoricoPaginado(() => Promise.resolve({ data: { x: 1 }, error: null })), "resposta sem linhas");
  await lancaCom(() => lerHistoricoPaginado(fonte(30).buscar, 10, 3), "acima do teto");
  igual((await lerHistoricoPaginado(fonte(29).buscar, 10, 3)).length, 29, "logo abaixo do teto lê tudo");
});
