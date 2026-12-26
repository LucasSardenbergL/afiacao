// Testa a fase das notas vivas (vivas.ts). O UPDATE em si é coberto por t4_test.ts.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-sync-nfes-recebidas/vivas_test.ts
import type { NFeParaVinculo } from "./reconciliacao.ts";
import { atualizarVivas, novaVivasSummary, type NotaViva, VIVAS_TETO } from "./vivas.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`${msg ? `${msg}: ` : ""}esperado ${jb}, veio ${ja}`);
}

const ISO = "2026-12-20T12:24:00-03:00";
const nota = (n: number): NotaViva => ({ nid_receb: n, nfe_chave_acesso: `chave-${n}` });
const det = (n: number, extra: Partial<NFeParaVinculo> = {}) =>
  ({ chave: `chave-${n}`, recebida: true, status: "RECEBIDO", data_recebimento_iso: ISO, ...extra }) as NFeParaVinculo;

async function rodar(o: {
  notas: NotaViva[] | Error;
  omie?: Record<number, NFeParaVinculo | Error>;
  noRun?: number[];
  lidos?: Array<[number, NFeParaVinculo]>;
  tempo?: () => boolean;
}) {
  const consultas: number[] = [];
  const gravados: unknown[][] = [];
  let teto = 0;
  const out = await atualizarVivas(
    {
      listar: (l) => { teto = l; return o.notas instanceof Error ? Promise.reject(o.notas) : Promise.resolve(o.notas); },
      consultar: (n) => {
        consultas.push(n);
        const d = o.omie?.[n];
        return d === undefined || d instanceof Error ? Promise.reject(d ?? new Error("sem fixture")) : Promise.resolve(d);
      },
      preencherT4: (...a) => { gravados.push(a); return Promise.resolve({ preenchidas: 1, nidDivergente: 0 }); },
    },
    new Set(o.noRun ?? []),
    new Map(o.lidos ?? []),
    (raw) => raw as NFeParaVinculo,
    { agoraIso: () => "agora", temTempo: o.tempo ?? (() => true) },
    novaVivasSummary(),
  );
  return { out, consultas, gravados, teto };
}

Deno.test("nota recebida grava o t4 da própria chave e do próprio recebimento", async () => {
  const r = await rodar({ notas: [nota(1)], omie: { 1: det(1) } });
  assertEquals(r.gravados, [["chave-1", 1, ISO, "agora"]]);
  assertEquals([r.out.listadas, r.out.consultadas, r.out.t4_preenchidos, r.out.erros], [1, 1, 1, 0]);
  assertEquals(r.teto, VIVAS_TETO);
});

Deno.test("ainda não recebida, sem data ou cancelada: não grava", async () => {
  const r = await rodar({
    notas: [nota(1), nota(2), nota(3)],
    omie: { 1: det(1, { recebida: false }), 2: det(2, { data_recebimento_iso: null }), 3: det(3, { status: "CANCELADO" }) },
  });
  assertEquals(r.gravados, []);
  assertEquals([r.out.ainda_a_caminho, r.out.erros], [3, 0]);
});

Deno.test("detalhe já lido pela sombra é reaproveitado, sem repetir a consulta, mesmo marcado como lido no run", async () => {
  const r = await rodar({ notas: [nota(1)], noRun: [1], lidos: [[1, det(1)]] });
  assertEquals(r.consultas, []);
  assertEquals([r.out.reaproveitadas, r.out.t4_preenchidos, r.out.ja_no_run], [1, 1, 0]);
});

Deno.test("lida pelo laço principal: não consulta de novo", async () => {
  const r = await rodar({ notas: [nota(1)], noRun: [1] });
  assertEquals([r.consultas, r.gravados], [[], []]);
  assertEquals(r.out.ja_no_run, 1);
});

Deno.test("chave do detalhe diferente da linha: erro contado, nada gravado", async () => {
  const r = await rodar({ notas: [nota(1)], omie: { 1: det(9) } });
  assertEquals([r.gravados.length, r.out.erros], [0, 1]);
});

Deno.test("falha numa consulta não grava e não impede a próxima", async () => {
  const r = await rodar({ notas: [nota(1), nota(2)], omie: { 1: new Error("REDUNDANT"), 2: det(2) } });
  assertEquals(r.gravados.map((g) => g[1]), [2]);
  assertEquals([r.out.erros, r.out.t4_preenchidos], [1, 1]);
});

Deno.test("falha ao listar vira erro visível, nunca 'nenhuma nota'", async () => {
  const r = await rodar({ notas: new Error("rls") });
  assertEquals([r.out.erros, r.out.listadas], [1, 0]);
});

Deno.test("nota repetida é tratada uma vez; sem tempo, conta o que ficou", async () => {
  let t = 1;
  const r = await rodar({ notas: [nota(1), nota(1), nota(2), nota(3)], omie: { 1: det(1) }, tempo: () => t-- > 0 });
  assertEquals([r.out.listadas, r.out.t4_preenchidos, r.out.puladas_por_tempo], [3, 1, 2]);
});
