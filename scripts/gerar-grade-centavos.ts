#!/usr/bin/env bun
/**
 * gerar-grade-centavos.ts — gera `db/fixtures/centavos-grade.tsv`, o CONTRATO de paridade do dono do total da linha
 * (Onda 3, F1): cada linha é `quantidade \t unitario \t desconto \t centavos`, os três operandos no texto de `String(x)`
 * (exatamente o que o JSON leva ao Postgres) e os centavos calculados pelo helper canônico
 * `supabase/functions/_shared/centavos-exato.ts`.
 *
 * Quem consome: `src/lib/pedido/__tests__/centavos.test.ts` (TS do front e do edge reproduzem a coluna 4) e
 * `db/test-centavos-paridade.sh` (o SQL `public.valor_da_linha` reproduz a coluna 4, executando no PG17).
 * Determinístico (LCG com semente fixa): regenerar sem mudar o helper dá o MESMO arquivo — o vitest confere isso.
 *
 *   bun scripts/gerar-grade-centavos.ts            # reescreve a fixture
 *   bun scripts/gerar-grade-centavos.ts --stdout   # imprime (o vitest compara com o arquivo commitado)
 */
import { writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { gerarGrade } from "./lib/grade-centavos.ts";

if (import.meta.main) {
  const conteudo = gerarGrade();
  if (process.argv.includes("--stdout")) process.stdout.write(conteudo);
  else writeFileSync(resolve(import.meta.dir, "../db/fixtures/centavos-grade.tsv"), conteudo);
}
