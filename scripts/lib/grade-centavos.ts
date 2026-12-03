/**
 * grade-centavos.ts — o gerador PURO da grade-contrato `db/fixtures/centavos-grade.tsv` (Onda 3, F1). Separado da CLI
 * (`scripts/gerar-grade-centavos.ts`) para o vitest do front importá-lo sem puxar `import.meta.main/dir` do Bun para o
 * typecheck do app (Codex F1, P1). Determinístico: LCG com semente fixa.
 */
import { centavosDaLinhaExata } from "../../supabase/functions/_shared/centavos-exato.ts";

export const CASOS_FIXOS: ReadonlyArray<readonly [number, number, number]> = [
  [1.0229, 1.080262, 0], [1.5, 2.01, 0], [3, 10.075, 0], [1, 1.005, 0], [1.003, 1.6999, 0], [1.0036, 1.111, 0],
  [2, 10.0026, 0], [1, 9.9974, 0], [100, 7.1249, 0], [1000, 0.104, 0], [0.4999999, 10.01, 0], [0.5, 2.01, 0.01],
  [1, 0.005, 0.01], [2, 50, 100], [1e-7, 1, 0], [0, 123.45, 0], [100, 12.3456, 0], [2, 10.121, 0], [2, 10.124, 0],
  [2, 10.125, 0], [1, 0.004, 0], [1.4999999, 10.01, 0], [2, 1.0229 * 1.080262, 0],
];

export function gerarGrade(): string {
  const linhas: string[] = [];
  const emite = (q: number, v: number, d: number) => {
    const c = centavosDaLinhaExata(q, v, d);
    if (!Number.isSafeInteger(c)) throw new Error(`grade gerou linha sem centavos: ${q} ${v} ${d}`);
    linhas.push(`${String(q)}\t${String(v)}\t${String(d)}\t${c}`);
  };
  for (const [q, v, d] of CASOS_FIXOS) emite(q, v, d);
  // Fronteira do meio centavo: unitários x,xx5 com quantidades que preservam (1, 3) e que deslocam (0,5, 1,5) o 5.
  for (let k = 0; k < 200; k += 1) for (const q of [1, 3, 0.5, 1.5]) emite(q, Number((k * 1.37 + 0.005).toFixed(3)), 0);
  let s = 20261202;
  const proximo = () => (s = (Math.imul(s, 1103515245) + 12345) >>> 0) / 2 ** 32;
  const comCasas = (max: number, casas: number) => Number((proximo() * max).toFixed(casas));
  for (let i = 0; i < 6000; i += 1) {
    const q = comCasas(1000, Math.floor(proximo() * 8));
    const v = comCasas(5000, Math.floor(proximo() * 7));
    // 30% com desconto; parte dele MAIOR que o bruto (linha negativa: meio centavo para longe do zero também abaixo de 0).
    const d = proximo() < 0.3 ? comCasas(proximo() < 0.1 ? 1e6 : 50, Math.floor(proximo() * 4)) : 0;
    emite(q, v, d);
  }
  return linhas.join("\n") + "\n";
}
