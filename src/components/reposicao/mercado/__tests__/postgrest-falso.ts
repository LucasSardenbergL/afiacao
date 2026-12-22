/**
 * PostgREST falso que APLICA os filtros e a capa CALADA de 1.000 linhas. Um mock que ignorava filtro
 * deixou passar mensagem falsa em produção (Onda 2); um que ignora a capa aprova leitura cortada.
 */
export type Linha = Record<string, unknown>;
export type Resp = { data: unknown; error: { message: string } | null; count: number | null };

export const banco: {
  linhas: Record<string, Linha[]>;
  /** Resposta fixa (falha/contagem nula) que substitui a leitura da tabela. */
  forcada: Record<string, Resp>;
  /** Uma entrada por leitura: `tabela|coluna.op.valor|…`. */
  leituras: string[];
} = { linhas: {}, forcada: {}, leituras: [] };

export const FALHA: Resp = { data: null, error: { message: "boom" }, count: null };
export const SEM_CONTAGEM: Resp = { data: [], error: null, count: null };

export function zerarBanco() {
  banco.linhas = {};
  banco.forcada = {};
  banco.leituras = [];
}

const campo = (l: Linha, caminho: string) =>
  caminho.split(".").reduce<unknown>((o, k) => (o as Linha | null)?.[k], l);

function builder(tabela: string) {
  let r = [...(banco.linhas[tabela] ?? [])];
  let total: number | null = null;
  const passos = [tabela];
  const filtro = (op: string, f: (v: never, alvo: never) => boolean) => (c: string, alvo: unknown) => {
    passos.push(`${c}.${op}.${String(alvo)}`);
    r = r.filter((l) => campo(l, c) != null && f(campo(l, c) as never, alvo as never));
    return q;
  };
  const ordens: Array<[string, number]> = [];
  const ordenar = () =>
    r.sort((x, y) => {
      for (const [c, s] of ordens) {
        const a = campo(x, c) as never, b = campo(y, c) as never;
        if (a < b) return -s;
        if (a > b) return s;
      }
      return 0;
    });
  const q: Record<string, unknown> = {
    select: () => q,
    eq: filtro("eq", (v, a) => v === a),
    neq: filtro("neq", (v, a) => v !== a),
    in: filtro("in", (v, a) => (a as unknown[]).includes(v)),
    lte: filtro("lte", (v, a) => v <= a),
    gte: filtro("gte", (v, a) => v >= a),
    gt: filtro("gt", (v, a) => v > a),
    lt: filtro("lt", (v, a) => v < a),
    ilike: filtro("ilike", (v, a) => String(v).toLowerCase().includes(String(a).replace(/%/g, "").toLowerCase())),
    order: (c: string, o?: { ascending?: boolean }) => {
      ordens.push([c, o?.ascending === false ? -1 : 1]);
      ordenar();
      return q;
    },
    single: () => (q.maybeSingle as () => unknown)(),
    maybeSingle: () => Promise.resolve(banco.forcada[tabela] ?? { data: r[0] ?? null, error: null, count: null }),
    // Escrita: aceita e não altera o banco falso — os testes olham o que a tela faz DEPOIS.
    update: () => q,
    limit: (n: number) => { total ??= r.length; r = r.slice(0, n); return q; },
    range: (de: number, ate: number) => { total ??= r.length; r = r.slice(de, ate + 1); return q; },
  };
  q.then = (ok: (r: Resp) => unknown, ko?: (e: unknown) => unknown) => {
    banco.leituras.push(passos.join("|"));
    return Promise.resolve(
      banco.forcada[tabela] ?? { data: r.slice(0, 1000), error: null, count: total ?? r.length },
    ).then(ok, ko);
  };
  return q;
}

export const supabaseFalso = {
  from: builder,
  rpc: () => Promise.resolve({ data: [], error: null }),
  functions: { invoke: () => Promise.resolve({ data: {}, error: null }) },
};
