// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import {
  type DepsInclusao,
  INCLUSAO_MAX_PAGINAS,
  JANELA_MAX_DIAS,
  janelaInclusao,
  type JanelaInclusao,
  LOOKBACK_INICIAL_DIAS,
  MARGEM_DIAS,
  sementeSemMarcador,
  varrerIncluidos,
} from "./inclusao-movimentos.ts";
import { type PaginaRefoto, SEM_TEMPO } from "./refoto-pagto-parcial.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

type Mov = { id: number };

/**
 * Omie de mentira com a forma MEDIDA em 02/12/2026 (oben, `ListarMovimentos {dDtIncDe, dDtIncAte}`, 7 dias:
 * nTotPaginas 5, nTotRegistros 393, nRegistros 100 na p1): cada página declara `nPagina`, `nTotPaginas`,
 * `nRegistros` e `nTotRegistros`. `adulterar` desvia a declaração para os casos fail-closed.
 */
function omie(
  paginas: Mov[][] | "null" | typeof SEM_TEMPO,
  opcoes: {
    coberto?: string | null;
    hoje?: string;
    adulterar?: (pagina: number, r: PaginaRefoto<Mov>) => PaginaRefoto<Mov>;
    gravarLanca?: number;
    descartarNaPagina?: number;
    lerLanca?: boolean;
  } = {},
) {
  const estado = { coberto: opcoes.coberto ?? null as string | null, gravados: [] as Mov[], chamadas: [] as string[], marcadorGravado: 0 };
  const deps: DepsInclusao<Mov> = {
    lerCoberto: () => opcoes.lerLanca ? Promise.reject(new Error("sync_state ilegível")) : Promise.resolve(estado.coberto),
    gravarCoberto: (dia) => {
      estado.coberto = dia;
      estado.marcadorGravado++;
      return Promise.resolve();
    },
    hoje: () => opcoes.hoje ?? "2026-12-02",
    listarPagina: (janela: JanelaInclusao, pagina: number) => {
      estado.chamadas.push(`${janela.de}..${janela.ate}:p${pagina}`);
      if (paginas === "null") return Promise.resolve(null);
      if (paginas === SEM_TEMPO) return Promise.resolve(SEM_TEMPO);
      const total = paginas.reduce((s, p) => s + p.length, 0);
      const movs = paginas[pagina - 1] ?? [];
      const r: PaginaRefoto<Mov> = movs.length === 0
        ? { movimentos: [], nPagina: 0, nTotPaginas: 0, nRegistros: 0, nTotRegistros: 0 }
        : { movimentos: movs, nPagina: pagina, nTotPaginas: paginas.length, nRegistros: movs.length, nTotRegistros: total };
      return Promise.resolve(opcoes.adulterar ? opcoes.adulterar(pagina, r) : r);
    },
    gravar: (movs, pagina) => {
      if (opcoes.gravarLanca === pagina) return Promise.reject(new Error("upsert falhou"));
      estado.gravados.push(...movs);
      const descartados = opcoes.descartarNaPagina === pagina ? 1 : 0;
      return Promise.resolve({ linhas: movs.length - descartados, descartados });
    },
  };
  return { deps, estado };
}

const pag = (n: number, base = 0): Mov[] => Array.from({ length: n }, (_, i) => ({ id: base + i }));

// ─── janela ───────────────────────────────────────────────────────────────────────────────────────────────

Deno.test("janela sem marcador: hoje − LOOKBACK_INICIAL_DIAS até hoje (alcança as baixas incluídas em 29/11)", () => {
  assertEquals(LOOKBACK_INICIAL_DIAS, 7);
  assertEquals(janelaInclusao(null, "2026-12-02"), { de: "2026-11-25", ate: "2026-12-01" });
});

Deno.test("janela com marcador de ontem: relê o dia coberto − MARGEM_DIAS até hoje", () => {
  assertEquals(MARGEM_DIAS, 1);
  assertEquals(janelaInclusao("2026-12-01", "2026-12-02"), { de: "2026-11-30", ate: "2026-12-02" });
  // Marcador = hoje (passada anterior do mesmo dia): relê ontem e hoje — inclusões de hoje depois da leitura.
  assertEquals(janelaInclusao("2026-12-02", "2026-12-02"), { de: "2026-12-01", ate: "2026-12-02" });
});

Deno.test("janela com marcador atrasado anda em fatias de JANELA_MAX_DIAS (nunca uma janela que não cabe)", () => {
  assertEquals(JANELA_MAX_DIAS, 7);
  assertEquals(janelaInclusao("2026-10-01", "2026-12-02"), { de: "2026-09-30", ate: "2026-10-06" });
});

Deno.test("janela: marcador no futuro vale como HOJE — relê a margem inteira (amanhã incluído)", () => {
  assertEquals(janelaInclusao("2027-01-10", "2026-12-02"), { de: "2026-12-01", ate: "2026-12-02" });
  assertEquals(janelaInclusao("2026-12-03", "2026-12-02"), { de: "2026-12-01", ate: "2026-12-02" });
});

Deno.test("semente sem marcador: a janela dela começa em hoje − LOOKBACK_INICIAL_DIAS", () => {
  assertEquals(janelaInclusao(sementeSemMarcador("2026-12-02"), "2026-12-02").de, "2026-11-25");
});

Deno.test("janela: marcador ilegível LANÇA com a marca do ramo (não vira 'começar de novo' calado)", () => {
  let msg = "";
  try {
    janelaInclusao("02/12/2026", "2026-12-02");
  } catch (e) {
    msg = (e as Error).message;
  }
  assertEquals(msg.startsWith("janelaInclusao: marcador ileg"), true, msg);
});

// ─── passada ──────────────────────────────────────────────────────────────────────────────────────────────

Deno.test("completo: grava todas as páginas até o fim DECLARADO, sem pedir a vazia, e avança o marcador para `ate`", async () => {
  const { deps, estado } = omie([pag(100), pag(100, 100), pag(93, 200)], { coberto: "2026-12-01" });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "completo");
  assertEquals(r.registros, 293);
  assertEquals(r.linhas, 293);
  assertEquals(estado.gravados.length, 293);
  assertEquals(estado.chamadas, ["2026-11-30..2026-12-02:p1", "2026-11-30..2026-12-02:p2", "2026-11-30..2026-12-02:p3"]);
  assertEquals(estado.coberto, "2026-12-02");
  assertEquals(r.coberto_ate, "2026-12-02");
});

Deno.test("fatia atrasada completa avança o marcador só até o fim da FATIA", async () => {
  const { deps, estado } = omie([pag(5)], { coberto: "2026-10-01" });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "completo");
  assertEquals(estado.coberto, "2026-10-06");
});

Deno.test("1ª passada sem marcador SEMEIA o início antes de ler: incompleta, a próxima não perde o 1º dia", async () => {
  const { deps, estado } = omie(SEM_TEMPO, { coberto: null });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "sem_tempo");
  assertEquals(estado.chamadas, ["2026-11-25..2026-12-01:p1"]);
  // Dia seguinte: a janela continua começando em 25/11.
  const seguinte = omie([pag(2)], { coberto: estado.coberto, hoje: "2026-12-03" });
  await varrerIncluidos(seguinte.deps);
  assertEquals(seguinte.estado.chamadas, ["2026-11-25..2026-12-01:p1"]);
});

Deno.test("mesmo registro em duas páginas (paginação deslizou) com total intacto: repetido, marcador mantido", async () => {
  const { deps, estado } = omie([pag(1), pag(1)], { coberto: "2026-12-01" });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "repetido");
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("dois itens idênticos na MESMA página não são repetição de paginação", async () => {
  const { deps, estado } = omie([[{ id: 7 }, { id: 7 }]], { coberto: "2026-12-01" });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "completo");
  assertEquals(estado.coberto, "2026-12-02");
});

Deno.test("movimento sem data resolvível (não vira linha): sem_data, marcador mantido", async () => {
  const { deps, estado } = omie([pag(100), pag(3, 100)], { coberto: "2026-12-01", descartarNaPagina: 1 });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "sem_data");
  assertEquals(r.descartados, 1);
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("p1 vazia com zero no total mas nRegistros/nTotPaginas dizendo outra coisa: incoerente", async () => {
  const { deps, estado } = omie([], {
    coberto: "2026-12-01",
    adulterar: (_p, r) => ({ ...r, nRegistros: 1, nTotPaginas: 2 }),
  });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "contagem_divergente");
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("p1 vazia com zero no total e SÓ nRegistros divergente: incoerente", async () => {
  const { deps, estado } = omie([], { coberto: "2026-12-01", adulterar: (_p, r) => ({ ...r, nRegistros: 1 }) });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "contagem_divergente");
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("sem inclusão: zero EXPLÍCITO na p1 = janela lida por inteiro — avança", async () => {
  const { deps, estado } = omie([], { coberto: "2026-12-01" });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "sem_inclusao");
  assertEquals(estado.coberto, "2026-12-02");
});

Deno.test("vazia SEM o zero declarado na p1 não prova nada — marcador mantido", async () => {
  const { deps, estado } = omie([], { coberto: "2026-12-01", adulterar: (_p, r) => ({ ...r, nTotRegistros: undefined }) });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "contagem_divergente");
  assertEquals(estado.marcadorGravado, 0);
  assertEquals(estado.coberto, "2026-12-01");
});

Deno.test("Omie sem resposta: falha_omie, marcador mantido (o que já foi gravado fica — linhas reais)", async () => {
  const { deps, estado } = omie("null", { coberto: "2026-12-01" });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "falha_omie");
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("sem budget: sem_tempo, marcador mantido", async () => {
  const { deps, estado } = omie(SEM_TEMPO, { coberto: "2026-12-01" });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "sem_tempo");
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("contagem incoerente (nRegistros ≠ tamanho) não avança o marcador", async () => {
  const { deps, estado } = omie([pag(100), pag(3, 100)], {
    coberto: "2026-12-01",
    adulterar: (p, r) => p === 2 ? { ...r, nRegistros: 4 } : r,
  });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "contagem_divergente");
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("total declarado muda entre páginas (inclusão no meio da leitura) não avança o marcador", async () => {
  const { deps, estado } = omie([pag(100), pag(3, 100)], {
    coberto: "2026-12-01",
    adulterar: (p, r) => p === 2 ? { ...r, nTotRegistros: 104 } : r,
  });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "contagem_divergente");
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("Σ nRegistros ≠ nTotRegistros no fim declarado não avança o marcador", async () => {
  const { deps, estado } = omie([pag(100), pag(3, 100)], {
    coberto: "2026-12-01",
    adulterar: (_p, r) => ({ ...r, nTotRegistros: 105 }),
  });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "contagem_divergente");
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("filtro ignorado (base inteira, nTotPaginas acima do teto): recusa ANTES de gravar", async () => {
  const { deps, estado } = omie([pag(100)], {
    coberto: "2026-12-01",
    adulterar: (_p, r) => ({ ...r, nTotPaginas: INCLUSAO_MAX_PAGINAS + 1, nTotRegistros: 100 * (INCLUSAO_MAX_PAGINAS + 1) }),
  });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "paginas_demais");
  assertEquals(estado.gravados.length, 0);
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("erro na gravação: desfecho erro com a mensagem, marcador mantido, nunca lança", async () => {
  const { deps, estado } = omie([pag(100), pag(3, 100)], { coberto: "2026-12-01", gravarLanca: 2 });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "erro");
  assertEquals(r.erro, "upsert falhou");
  assertEquals(estado.marcadorGravado, 0);
});

Deno.test("marcador ilegível na leitura: desfecho erro, nenhuma chamada ao Omie", async () => {
  const { deps, estado } = omie([pag(3)], { lerLanca: true });
  const r = await varrerIncluidos(deps);
  assertEquals(r.desfecho, "erro");
  assertEquals(r.erro, "sync_state ilegível");
  assertEquals(estado.chamadas.length, 0);
});
