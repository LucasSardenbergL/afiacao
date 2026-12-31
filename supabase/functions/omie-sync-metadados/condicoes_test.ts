// Roda com: deno test --no-remote supabase/functions/omie-sync-metadados/condicoes_test.ts
// A regra: o que veio do Omie é gravado; o que sumiu só é inativado na 2ª leitura completa seguida.
import {
  type CondicaoLocal,
  type CondicaoOmie,
  CONDICOES_POR_PAGINA,
  type IoCondicoes,
  lerCondicao,
  limiteCondicoesAusentes,
  type RegistroCondicoes,
  sincronizarCondicoes,
} from "./condicoes.ts";

function igual(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}

const AGORA = Date.parse("2026-12-31T08:31:00Z");
const ONTEM = "2026-12-30T08:31:00Z";
const cod = (i: number) => `C${String(i).padStart(2, "0")}`;
const doOmie = (codigo: string) => ({ nCodigo: codigo, cDescricao: `Para ${codigo}`, nParcelas: 1 });
const TODAS = Array.from({ length: 60 }, (_, i) => cod(i));
const locaisDe = (codigos: string[]): CondicaoLocal[] => codigos.map((codigo) => ({ codigo, num_parcelas: 1, ativo: true }));

function cenario(o: {
  omie?: Array<Record<string, unknown>>;
  declarado?: number | null;
  anterior?: { codigos: unknown; run_at: unknown } | null;
  locais?: CondicaoLocal[];
  io?: Partial<IoCondicoes>;
}) {
  const omie = o.omie ?? TODAS.map(doOmie);
  const paginas = Math.max(1, Math.ceil(omie.length / CONDICOES_POR_PAGINA));
  const gravadas: CondicaoOmie[] = [];
  const pedidas: string[][] = [];
  const registros: RegistroCondicoes[] = [];
  const io: IoCondicoes = {
    agora: () => AGORA,
    pagina: (n) =>
      Promise.resolve({
        total_de_paginas: paginas,
        ...(o.declarado === null ? {} : { total_de_registros: o.declarado ?? omie.length }),
        cadastros: omie.slice((n - 1) * CONDICOES_POR_PAGINA, n * CONDICOES_POR_PAGINA),
      }),
    lerAnterior: () => Promise.resolve(o.anterior ?? null),
    lerLocais: () => Promise.resolve(o.locais ?? locaisDe(TODAS)),
    gravar: (l) => Promise.resolve(void gravadas.push(...l)),
    inativar: (c) => Promise.resolve((pedidas.push(c), c)),
    registrar: (r) => Promise.resolve(void registros.push(r)),
    ...o.io,
  };
  return { io, gravadas, pedidas, registros };
}
const sem = (...fora: string[]) => TODAS.filter((c) => !fora.includes(c)).map(doOmie);

Deno.test("grava tudo o que veio, das duas páginas, inclusive condição nova", async () => {
  const c = cenario({ omie: [...TODAS, "NOV"].map(doOmie) });
  const r = await sincronizarCondicoes(c.io);
  igual([r.status, r.gravadas, r.inativadas], ["complete", 61, []]);
  igual(c.gravadas.at(-1), { codigo: "NOV", descricao: "Para NOV", num_parcelas: 1, ativo: true });
  igual(c.registros.map((x) => x.status), ["running", "complete"]);
});

Deno.test("1ª ausência só vira candidata", async () => {
  const c = cenario({ omie: sem("C07") });
  const r = await sincronizarCondicoes(c.io);
  igual([r.status, r.ausentes, c.pedidas], ["complete", ["C07"], []]);
  igual([c.registros[1].metadata.codigos, c.registros[1].metadata.run_at], [["C07"], new Date(AGORA).toISOString()]);
});

Deno.test("2ª ausência seguida inativa só a que já faltava", async () => {
  const c = cenario({ omie: sem("C07", "C08"), anterior: { codigos: ["C08", "C09"], run_at: ONTEM } });
  igual((await sincronizarCondicoes(c.io)).inativadas, ["C08"]);
  igual(c.pedidas, [["C08"]]);
});

Deno.test("leitura anterior colada ou velha demais não confirma", async () => {
  for (const run_at of ["2026-12-31T06:31:00Z", "2026-12-29T08:31:00Z", "lixo", null]) {
    const c = cenario({ omie: sem("C08"), anterior: { codigos: ["C08"], run_at } });
    await sincronizarCondicoes(c.io);
    igual(c.pedidas, []);
  }
});

Deno.test("lista incompleta grava o que veio, não inativa e acusa", async () => {
  const anterior = { codigos: ["C08"], run_at: ONTEM };
  const casos = [
    { omie: sem("C08"), declarado: 60 }, // o Omie diz que há mais do que veio
    { omie: sem("C08"), declarado: null }, // sem total não há como saber
    { omie: [...sem("C08"), { nCodigo: "X01" }], declarado: 59 }, // item sem descrição, com o total batendo
    { omie: [] },
  ];
  for (const caso of casos) {
    const c = cenario({ ...caso, anterior });
    const r = await sincronizarCondicoes(c.io);
    igual([r.status, c.pedidas, c.registros.at(-1)?.metadata.codigos], ["error", [], null]);
  }
});

Deno.test("ausência em massa passa do teto e não inativa", async () => {
  const fora = TODAS.slice(0, limiteCondicoesAusentes(60) + 1);
  const c = cenario({ omie: sem(...fora), anterior: { codigos: fora, run_at: ONTEM } });
  igual([(await sincronizarCondicoes(c.io)).status, c.pedidas], ["error", []]);
  const noTeto = cenario({ omie: sem(...fora.slice(1)), anterior: { codigos: fora, run_at: ONTEM } });
  igual((await sincronizarCondicoes(noTeto.io)).inativadas, fora.slice(1));
});

Deno.test("falha do Omie ou do banco vira error, sem inativar", async () => {
  const falha = () => Promise.reject(new Error("caiu"));
  for (const io of [{ pagina: falha }, { gravar: falha }, { lerLocais: falha }, { lerAnterior: falha }]) {
    const c = cenario({ omie: sem("C08"), anterior: { codigos: ["C08"], run_at: ONTEM }, io });
    const r = await sincronizarCondicoes(c.io);
    igual([r.status, r.erro, c.pedidas, c.registros.at(-1)?.status], ["error", "caiu", [], "error"]);
  }
});

Deno.test("página vazia no meio aborta antes de gravar", async () => {
  const c = cenario({ io: { pagina: (n) => Promise.resolve({ total_de_paginas: 3, cadastros: n === 2 ? [] : TODAS.map(doOmie) }) } });
  igual([(await sincronizarCondicoes(c.io)).status, c.gravadas.length], ["error", 0]);
});

Deno.test("número de parcelas ilegível preserva o que já se sabia", async () => {
  const c = cenario({
    omie: [{ nCodigo: "030", cDescricao: "Para 30 dias" }, { nCodigo: "031", cDescricao: "Nova" }],
    locais: [{ codigo: "030", num_parcelas: 4, ativo: true }],
  });
  await sincronizarCondicoes(c.io);
  igual(c.gravadas.map((x) => x.num_parcelas), [4, null]);
});

Deno.test("código mantém os zeros à esquerda, mesmo vindo como número", () => {
  igual(lerCondicao({ nCodigo: 6, cDescricao: "6 Parcelas", nParcelas: 6 })?.codigo, "006");
  igual(lerCondicao({ nCodigo: "A1", cDescricao: "x" })?.codigo, "A1");
  igual(lerCondicao({ nCodigo: "000", cDescricao: "A Vista", nParcelas: "1" }), {
    codigo: "000",
    descricao: "A Vista",
    num_parcelas: 1,
    ativo: true,
  });
});
