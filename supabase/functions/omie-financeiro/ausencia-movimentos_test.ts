// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import { janelaAusencia, lerCicloIniciadoEm } from "./ausencia-movimentos.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

Deno.test("janela: fim é o dia (SP) do arranque do ciclo quando o pedido vai além", () => {
  // 29/11 02:00Z ainda é 28/11 em SP: linha datada de 29/11 pode ter caído em página já passada
  assertEquals(
    janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T02:00:00Z"), dataInicioIso: "2026-08-29", dataFimIso: "2026-11-29" }),
    { desde: "2026-08-29", ate: "2026-11-28" },
  );
});

Deno.test("janela: fim pedido mais curto que o arranque prevalece", () => {
  assertEquals(
    janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T15:00:00Z"), dataInicioIso: "2024-01-01", dataFimIso: "2025-12-31" }),
    { desde: "2024-01-01", ate: "2025-12-31" },
  );
});

Deno.test("janela: sem ciclo conhecido, sem início ou janela vazia ⇒ null (não marca)", () => {
  assertEquals(janelaAusencia({ cicloIniciadoEm: null, dataInicioIso: "2026-09-01", dataFimIso: "2026-11-29" }), null);
  assertEquals(janelaAusencia({ cicloIniciadoEm: new Date("x"), dataInicioIso: "2026-09-01", dataFimIso: null }), null);
  assertEquals(janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T15:00:00Z"), dataInicioIso: null, dataFimIso: null }), null);
  assertEquals(janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T15:00:00Z"), dataInicioIso: "29/11/2026", dataFimIso: null }), null);
  assertEquals(janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T15:00:00Z"), dataInicioIso: "2026-12-01", dataFimIso: null }), null);
});

Deno.test("cursor: ciclo ilegível vira null, nunca 'agora'", () => {
  assertEquals(lerCicloIniciadoEm(null), null);
  assertEquals(lerCicloIniciadoEm(""), null);
  assertEquals(lerCicloIniciadoEm(123), null);
  assertEquals(lerCicloIniciadoEm("lixo"), null);
  assertEquals(lerCicloIniciadoEm("2026-11-29T10:00:00+00:00")?.toISOString(), "2026-11-29T10:00:00.000Z");
});
