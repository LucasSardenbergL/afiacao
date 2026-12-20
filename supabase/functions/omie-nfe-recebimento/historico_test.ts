import { validarHistorico } from "./historico.ts";

const linhas = (n: number) => Array.from({ length: n }, (_, i) => ({ id: i }));
const igual = (a: unknown, b: unknown, m: string) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${m}: ${JSON.stringify(a)} ≠ ${JSON.stringify(b)}`); };
const lancaCom = (f: () => unknown, marca: string) => {
  try { f(); } catch (e) { if (String(e).includes(marca)) return; throw new Error(`lançou outra coisa: ${e}`); }
  throw new Error(`não lançou (${marca})`);
};

Deno.test("1.5-B 9ª: histórico completo (count === linhas, abaixo do teto, ids distintos) é aceito na ordem", () => {
  for (const n of [0, 1, 999]) {
    const r = validarHistorico<{ id: number }>({ data: linhas(n), error: null, count: n });
    igual(r.map((x) => x.id), linhas(n).map((x) => x.id), `n=${n}`);
  }
});

Deno.test("1.5-B 9ª: página curta (servidor com max-rows 500: 500 de 502) → LANÇA 'histórico incompleto'", () => {
  lancaCom(() => validarHistorico({ data: linhas(500), error: null, count: 502 }), "500 de 502 linhas");
});

Deno.test("1.5-B 9ª: página repetida (ids duplicados) → LANÇA, mesmo com count batendo", () => {
  const rep = [...linhas(3), { id: 1 }];
  lancaCom(() => validarHistorico({ data: rep, error: null, count: 4 }), "id repetido");
  lancaCom(() => validarHistorico({ data: [{ id: 0 }, {}], error: null, count: 2 }), "linha sem id");
});

Deno.test("1.5-B 9ª: leitura sem prova de completude → LANÇA (count ausente, teto, erro, sem linhas)", () => {
  lancaCom(() => validarHistorico({ data: linhas(3), error: null, count: null }), "contagem ausente");
  lancaCom(() => validarHistorico({ data: linhas(1000), error: null, count: 1000 }), "acima do teto");
  lancaCom(() => validarHistorico({ data: linhas(10), error: null, count: 10 }, 10), "acima do teto");
  lancaCom(() => validarHistorico({ data: null, error: { message: "timeout" }, count: null }), "timeout");
  lancaCom(() => validarHistorico({ data: { x: 1 }, error: null, count: 1 }), "resposta sem linhas");
});
