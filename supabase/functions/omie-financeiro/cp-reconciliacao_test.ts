// Testa o CÓDIGO REAL de cp-reconciliacao.ts no runtime real (Deno), com dependências falsas.
// Roda com: deno test supabase/functions/omie-financeiro/cp-reconciliacao_test.ts
import { type DepsReconciliacaoCP, executarReconciliacaoCP, MAX_PROVAS_CP_POR_RUN, RESERVA_FECHAMENTO_CP_MS } from "./cp-reconciliacao.ts";
import type { RespostaProva } from "./cr-incremental.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(msg ?? `assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}
async function rejeitaCom(p: Promise<unknown>, marca: string) {
  try {
    await p;
  } catch (e) {
    const m = e instanceof Error ? e.message : String(e);
    if (!m.includes(marca)) throw new Error(`lançou, mas sem a marca [${marca}]: ${m}`);
    return;
  }
  throw new Error(`esperava lançar com [${marca}]`);
}

const INICIO = "2026-11-29T14:00:00.000Z";
type Chamada = { fornecedor: number; janela: { de: string; ate: string } | null };

function falsas(o: {
  candidatos?: unknown[];
  marcarErro?: { code?: string; message?: string };
  provas?: (f: number, j: { de: string; ate: string } | null) => RespostaProva;
  orcamento?: () => number;
  confirmarRetorno?: { data: unknown; error: { code?: string; message?: string } | null };
}) {
  const chamadas: Chamada[] = [];
  const confirmados: unknown[] = [];
  const deps: DepsReconciliacaoCP = {
    marcarAusentes: () =>
      Promise.resolve(o.marcarErro
        ? { data: null, error: o.marcarErro }
        : { data: { universo: 10, ausentes: 1, marcados: 0, limpos: 0, candidatos: o.candidatos ?? [] }, error: null }),
    listarProva: (f, j) => {
      chamadas.push({ fornecedor: f, janela: j });
      return Promise.resolve((o.provas ?? (() => vazio))(f, j));
    },
    marcarConfirmados: (c) => {
      confirmados.push(...c);
      return Promise.resolve(o.confirmarRetorno ?? { data: { marcados: c.length, bloqueados_fechamento: 0 }, error: null });
    },
    orcamentoRestanteMs: o.orcamento ?? (() => 90_000),
    agoraIso: () => "2026-11-29T14:05:00.000Z",
    embaralhar: (xs) => xs,
  };
  return { deps, chamadas, confirmados };
}
const vazio: RespostaProva = { totalDePaginas: 0, totalDeRegistros: 0, titulos: [] };
const t = (c: number, f: number) => ({ codigo_lancamento_omie: c, codigo_cliente_fornecedor: f });
const cand = (codigo: number, fornecedor: number | null, emissao: string | null = "2026-06-03", vistos: unknown = []) => ({ codigo, fornecedor, emissao, vistos_fornecedor: vistos });

Deno.test("ausente na listagem inteira do fornecedor → confirmado, com 1 chamada para todas as parcelas dele", async () => {
  const f = falsas({
    candidatos: [cand(11, 900), cand(12, 900), cand(13, 900)],
    provas: () => ({ totalDePaginas: 1, totalDeRegistros: 2, titulos: [t(1, 900), t(2, 900)] }),
  });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals(f.chamadas, [{ fornecedor: 900, janela: null }]);
  assertEquals(r.confirmados, 3);
  assertEquals(r.excluidos_marcados, 3);
  const e = (f.confirmados[0] as { evidencia: Record<string, unknown> }).evidencia;
  assertEquals([e.fornecedor, e.emissao_de, e.total_de_registros, e.consultado_em], [900, null, 2, "2026-11-29T14:05:00.000Z"]);
  assertEquals("cliente" in e, false, "evidência de CP fala em fornecedor, não cliente");
});

Deno.test("presente na listagem → não confirma (título real nunca muda)", async () => {
  const f = falsas({
    candidatos: [cand(11, 900)],
    provas: () => ({ totalDePaginas: 1, totalDeRegistros: 2, titulos: [t(11, 900), t(2, 900)] }),
  });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.presentes, r.confirmados, f.confirmados.length], [1, 0, 0]);
});

Deno.test("fornecedor com ≥100 títulos cai na janela de emissão; ausente nela → confirma com a janela na evidência", async () => {
  const cheia = { totalDePaginas: 3, totalDeRegistros: 250, titulos: Array.from({ length: 100 }, (_, i) => t(1000 + i, 900)) };
  const f = falsas({
    candidatos: [cand(11, 900, "2026-06-03")],
    provas: (_f, j) => (j ? { totalDePaginas: 1, totalDeRegistros: 1, titulos: [t(5, 900)] } : cheia),
  });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals(f.chamadas, [{ fornecedor: 900, janela: null }, { fornecedor: 900, janela: { de: "02/06/2026", ate: "04/06/2026" } }]);
  assertEquals(r.confirmados, 1);
  const e = (f.confirmados[0] as { evidencia: Record<string, unknown> }).evidencia;
  assertEquals([e.emissao_de, e.emissao_ate], ["02/06/2026", "04/06/2026"]);
});

Deno.test("fornecedor multipágina e candidato SEM emissão → inconclusivo, nunca confirma", async () => {
  const cheia = { totalDePaginas: 3, totalDeRegistros: 250, titulos: Array.from({ length: 100 }, (_, i) => t(1000 + i, 900)) };
  const f = falsas({ candidatos: [cand(11, 900, null)], provas: () => cheia });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.inconclusivos, r.confirmados, f.chamadas.length], [1, 0, 1]);
});

Deno.test("filtro de fornecedor ignorado pelo Omie (título de outro) → inconclusivo", async () => {
  const f = falsas({ candidatos: [cand(11, 900)], provas: () => ({ totalDePaginas: 1, totalDeRegistros: 1, titulos: [t(5, 777)] }) });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.inconclusivos, r.confirmados], [1, 0]);
});

Deno.test("contagem ausente na resposta → inconclusivo (vazio sem contagem não prova nada)", async () => {
  const f = falsas({ candidatos: [cand(11, 900)], provas: () => ({ totalDePaginas: undefined, totalDeRegistros: undefined, titulos: [] }) });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.inconclusivos, r.confirmados], [1, 0]);
});

Deno.test("candidato sem fornecedor ou malformado → inconclusivo, sem chamada ao Omie", async () => {
  const f = falsas({ candidatos: [cand(11, null), { codigo: "x" }, null] });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.inconclusivos, f.chamadas.length], [3, 0]);
});

Deno.test("teto de provas por run: o excedente é ADIADO, não inconclusivo nem confirmado", async () => {
  const cands = Array.from({ length: MAX_PROVAS_CP_POR_RUN + 3 }, (_, i) => cand(100 + i, 500 + i));
  const f = falsas({ candidatos: cands });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([f.chamadas.length, r.adiados, r.confirmados], [MAX_PROVAS_CP_POR_RUN, 3, MAX_PROVAS_CP_POR_RUN]);
});

Deno.test("sem budget para fechar o run: nenhuma prova é feita, todos adiados", async () => {
  const f = falsas({ candidatos: [cand(11, 900)], orcamento: () => RESERVA_FECHAMENTO_CP_MS - 1 });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([f.chamadas.length, r.adiados, f.confirmados.length], [0, 1, 0]);
});

Deno.test("RPC ausente (migration não aplicada) → indisponível, sem lançar e sem chamar o Omie", async () => {
  const f = falsas({ marcarErro: { code: "PGRST202", message: "Could not find the function public.fin_cp_marcar_ausentes" } });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.reconciliacao, f.chamadas.length], ["indisponivel", 0]);
});

Deno.test("TETO do SQL (ou qualquer outro erro do marcar) LANÇA — fin_sync_log=error, não silêncio", async () => {
  const f = falsas({ marcarErro: { code: "P0001", message: "fin_cp_marcar_ausentes: TETO — 40 ausentes recentes" } });
  await rejeitaCom(executarReconciliacaoCP(INICIO, f.deps), "CP marcar_ausentes: fin_cp_marcar_ausentes: TETO");
});

Deno.test("42883 de OUTRA função dentro do RPC não é 'migration ausente' — lança", async () => {
  const f = falsas({ marcarErro: { code: "42883", message: "function public.outra() does not exist" } });
  await rejeitaCom(executarReconciliacaoCP(INICIO, f.deps), "CP marcar_ausentes: function public.outra()");
});

Deno.test("retorno do confirmar sem contagem LANÇA (não fabrica 0 marcado)", async () => {
  const f = falsas({ candidatos: [cand(11, 900)], confirmarRetorno: { data: { pedidos: 1 }, error: null } });
  await rejeitaCom(executarReconciliacaoCP(INICIO, f.deps), "CP marcar_excluidos_confirmados: retorno sem contagem");
});

Deno.test("erro do confirmar LANÇA com a mensagem do banco", async () => {
  const f = falsas({ candidatos: [cand(11, 900)], confirmarRetorno: { data: null, error: { code: "P0001", message: "registro divergente" } } });
  await rejeitaCom(executarReconciliacaoCP(INICIO, f.deps), "CP marcar_excluidos_confirmados: registro divergente");
});

Deno.test("retorno do marcar sem lista de candidatos LANÇA", async () => {
  const f = falsas({});
  f.deps.marcarAusentes = () => Promise.resolve({ data: { universo: 3 }, error: null });
  await rejeitaCom(executarReconciliacaoCP(INICIO, f.deps), "CP marcar_ausentes: retorno sem lista de candidatos");
});

Deno.test("controle positivo: título do fornecedor visto no ciclo AUSENTE da listagem-prova → inconclusivo", async () => {
  const f = falsas({
    candidatos: [cand(11, 900, "2026-06-03", [50, 51])],
    provas: () => ({ totalDePaginas: 1, totalDeRegistros: 1, titulos: [t(50, 900)] }),
  });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.inconclusivos, r.confirmados], [1, 0]);
});

Deno.test("controle positivo: vazio com título fresco do fornecedor (filtro do Omie mudou) → inconclusivo", async () => {
  const f = falsas({ candidatos: [cand(11, 900, "2026-06-03", [50])] });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.inconclusivos, r.confirmados], [1, 0]);
});

Deno.test("controle positivo presente → confirma", async () => {
  const f = falsas({
    candidatos: [cand(11, 900, "2026-06-03", [50, 51])],
    provas: () => ({ totalDePaginas: 1, totalDeRegistros: 2, titulos: [t(50, 900), t(51, 900)] }),
  });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals(r.confirmados, 1);
});

Deno.test("controle positivo ilegível (ausente no RPC) → inconclusivo, nunca 'sem controle'", async () => {
  const f = falsas({ candidatos: [{ codigo: 11, fornecedor: 900, emissao: "2026-06-03" }] });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.inconclusivos, r.confirmados], [1, 0]);
});

Deno.test("prova que LANÇA vira inconclusivo contado, não derruba o run nem repete a chamada", async () => {
  const f = falsas({
    candidatos: [cand(11, 900), cand(12, 900), cand(13, 901)],
    provas: (fo) => { if (fo === 900) throw new Error("fault 5113"); return vazio; },
  });
  const r = await executarReconciliacaoCP(INICIO, f.deps);
  assertEquals([r.falhas_prova, r.inconclusivos, r.confirmados, f.chamadas.length], [1, 2, 1, 2]);
});
