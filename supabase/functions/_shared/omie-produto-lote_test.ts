// Testa a leitura PURA do controle de lote do cadastro Omie (`_shared/omie-produto-lote.ts`).
// Roda com: deno test --no-remote supabase/functions/_shared/omie-produto-lote_test.ts
//
// A regra: ausente ≠ zero. Só sai "S"/"N"/inteiro quando o Omie mandou isso; o resto é null.
import { lerLoteCadastro } from "./omie-produto-lote.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(msg ?? `assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}

Deno.test("produto com lote (shape real da Oben): S / 720", () => {
  assertEquals(lerLoteCadastro({ produto_lote: "S", dias_validade_lote: 720 }), {
    produto_lote: "S",
    dias_validade_lote: 720,
  });
});

Deno.test("produto sem lote (shape real da Colacor): N / 0 — o 0 que o Omie MANDOU é 0", () => {
  assertEquals(lerLoteCadastro({ produto_lote: "N", dias_validade_lote: 0 }), {
    produto_lote: "N",
    dias_validade_lote: 0,
  });
});

Deno.test("campos AUSENTES viram null, nunca 'N' nem 0", () => {
  const semCampos: Record<string, unknown> = { codigo: "X" };
  assertEquals(lerLoteCadastro(semCampos), { produto_lote: null, dias_validade_lote: null });
  assertEquals(lerLoteCadastro(undefined), { produto_lote: null, dias_validade_lote: null });
  assertEquals(lerLoteCadastro(null), { produto_lote: null, dias_validade_lote: null });
});

Deno.test("flag vazio, null ou fora do contrato vira null", () => {
  for (const v of ["", " ", null, "X", "SIM", 1, true]) {
    assertEquals(lerLoteCadastro({ produto_lote: v }).produto_lote, null, `flag ${JSON.stringify(v)}`);
  }
});

Deno.test("flag com caixa/espaço é normalizado", () => {
  assertEquals(lerLoteCadastro({ produto_lote: " s " }).produto_lote, "S");
  assertEquals(lerLoteCadastro({ produto_lote: "n" }).produto_lote, "N");
});

Deno.test("dias como string numérica é aceito; vazio, negativo, fracionário e NaN viram null", () => {
  assertEquals(lerLoteCadastro({ dias_validade_lote: "365" }).dias_validade_lote, 365);
  for (const v of ["", " ", "abc", "-5", "1.5", -1, 1.5, Number.NaN, Infinity, null]) {
    assertEquals(lerLoteCadastro({ dias_validade_lote: v }).dias_validade_lote, null, `dias ${String(v)}`);
  }
});
