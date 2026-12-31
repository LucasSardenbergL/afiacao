/**
 * Anos oferecidos nos seletores do financeiro: do primeiro ano com dado até o ano corrente.
 * A lista era escrita à mão em 7 telas e parava em 2026 (#4905).
 */
export function anosDoSeletor(primeiroAno: number, hoje: Date = new Date()): number[] {
  const ultimo = Math.max(primeiroAno, hoje.getFullYear());
  return Array.from({ length: ultimo - primeiroAno + 1 }, (_, i) => primeiroAno + i);
}
