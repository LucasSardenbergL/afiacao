// Testes da janela do run (janela.ts). Roda com:
// deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-sync-vendas-items/
// Assert LOCAL (sem jsr:): `test:edges` roda com `--no-remote`. Compara por JSON — os valores são planos.
function assertEquals(a: unknown, b: unknown) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`esperava ${jb}, veio ${ja}`);
}
import { MAX_DIAS_JANELA_EXPLICITA, resolverJanela } from "./janela.ts";

// 12/12/2026 15:00 UTC = 12:00 em São Paulo.
const AGORA = new Date("2026-12-12T15:00:00Z");

function erro(body: Record<string, unknown>, agora = AGORA): string {
  const r = resolverJanela(body, agora);
  if (r.ok) throw new Error(`esperava erro, veio janela ${JSON.stringify(r.janela)}`);
  return r.erro;
}

Deno.test("janela explícita: o backfill de maio passa e ecoa o intervalo pedido", () => {
  assertEquals(resolverJanela({ data_inicial: "2026-05-11", data_final: "2026-05-20" }, AGORA), {
    ok: true,
    janela: { inicio: "2026-05-11", fim: "2026-05-20", origem: "explicita" },
  });
});

Deno.test("janela explícita: só uma das duas datas é erro (nunca completa com hoje)", () => {
  assertEquals(erro({ data_inicial: "2026-05-11" }), "data_inicial e data_final vêm juntas (janela explícita)");
  assertEquals(erro({ data_final: "2026-05-20" }), "data_inicial e data_final vêm juntas (janela explícita)");
});

Deno.test("janela explícita: data inexistente ou fora do formato é erro", () => {
  const msg = "data_inicial/data_final precisam ser datas válidas em YYYY-MM-DD";
  assertEquals(erro({ data_inicial: "2026-02-30", data_final: "2026-03-05" }), msg);
  assertEquals(erro({ data_inicial: "11/05/2026", data_final: "2026-05-20" }), msg);
  assertEquals(erro({ data_inicial: 20260511, data_final: "2026-05-20" }), msg);
});

Deno.test("janela explícita: invertida e futura são erro", () => {
  assertEquals(erro({ data_inicial: "2026-05-20", data_final: "2026-05-11" }), "data_inicial depois de data_final");
  assertEquals(erro({ data_inicial: "2026-12-10", data_final: "2026-12-13" }), "data_final no futuro");
});

Deno.test("janela explícita: hoje é o dia de São Paulo, não o UTC", () => {
  // 13/12 01:00 UTC = 12/12 22:00 em SP: 13/12 ainda é futuro.
  const noite = new Date("2026-12-13T01:00:00Z");
  assertEquals(erro({ data_inicial: "2026-12-13", data_final: "2026-12-13" }, noite), "data_final no futuro");
});

Deno.test("janela explícita: o teto é inclusivo (31 passa, 32 é erro)", () => {
  const ok = resolverJanela({ data_inicial: "2026-05-01", data_final: "2026-05-31" }, AGORA);
  assertEquals(ok.ok, true);
  assertEquals(
    erro({ data_inicial: "2026-05-01", data_final: "2026-06-01" }),
    `janela explícita de 32 dias passa do teto de ${MAX_DIAS_JANELA_EXPLICITA} (fatie o backfill)`,
  );
});

Deno.test("sem datas: `dias` até hoje (SP), default 180 preservado", () => {
  assertEquals(resolverJanela({ dias: 3 }, AGORA), {
    ok: true,
    janela: { inicio: "2026-12-09", fim: "2026-12-12", origem: "dias" },
  });
  assertEquals(resolverJanela({}, AGORA), {
    ok: true,
    janela: { inicio: "2026-06-15", fim: "2026-12-12", origem: "dias" },
  });
});

Deno.test("janela explícita: campo presente com null é erro, não cai no default de 180", () => {
  assertEquals(
    erro({ data_inicial: null, data_final: null }),
    "data_inicial/data_final precisam ser datas válidas em YYYY-MM-DD",
  );
});

Deno.test("dias presente precisa ser inteiro em [0, 366]", () => {
  const msg = "dias precisa ser inteiro entre 0 e 366";
  assertEquals(erro({ dias: -1 }), msg);
  assertEquals(erro({ dias: 3.5 }), msg);
  assertEquals(erro({ dias: "3" }), msg);
  assertEquals(erro({ dias: 367 }), msg);
  assertEquals(resolverJanela({ dias: 30 }, AGORA), {
    ok: true,
    janela: { inicio: "2026-11-12", fim: "2026-12-12", origem: "dias" },
  });
});
