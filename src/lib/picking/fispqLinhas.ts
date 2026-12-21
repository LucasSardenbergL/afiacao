// Reconstrução de linhas a partir dos itens de texto do pdf.js (puro, testável sem pdf.js).
export interface ItemTexto {
  str: string;
  x: number;
  y: number;
}

/** Tolerância vertical (pt) para considerar dois itens na mesma linha. */
const TOLERANCIA_Y = 2.5;

export function agruparEmLinhas(itens: readonly ItemTexto[]): string[] {
  const validos = itens.filter((i) => i.str.trim() !== "");
  // PDF: y cresce para CIMA → ordem de leitura = y decrescente, depois x crescente.
  const ordenados = [...validos].sort((a, b) => b.y - a.y || a.x - b.x);
  const grupos: ItemTexto[][] = [];
  for (const it of ordenados) {
    const g = grupos[grupos.length - 1];
    if (g && Math.abs(g[0].y - it.y) <= TOLERANCIA_Y) g.push(it);
    else grupos.push([it]);
  }
  return grupos.map((g) =>
    [...g]
      .sort((a, b) => a.x - b.x)
      .map((i) => i.str)
      .join(" ")
      .replace(/\s+/g, " ")
      .trim(),
  );
}
