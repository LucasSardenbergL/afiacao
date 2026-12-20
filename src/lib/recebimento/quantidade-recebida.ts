/**
 * "Recebi N" (Recebimento 1.2): o que o conferente digitou vira a quantidade de UM evento de contagem.
 *
 * Por item: N unidades de estoque. Por embalagem: N embalagens × M unidades por embalagem — o M é o que o
 * conferente LÊ no rótulo da caixa (o banco não tem fator de embalagem confiável; a conversão versionada
 * do 1.1 não muda e a esperada também não). O banco recusa embalagem incoerente (CHECK), mas a tela
 * responde antes, com o motivo.
 *
 * Só inteiros positivos: a coluna é `integer`, e "1,5 caixa" não é contagem física.
 */
export interface EntradaQuantidade {
  texto: string;
  porEmbalagem: boolean;
  unidadesPorEmbalagemTexto: string;
}

export type QuantidadeInterpretada =
  | { ok: true; quantidade: number; embalagens: number | null; unidadesPorEmbalagem: number | null }
  | { ok: false; motivo: string };

/** Teto de sanidade por toque: acima disso é quase certamente digitação errada (estorno existe, mas custa). */
export const TETO_POR_TOQUE = 100_000;

function inteiroPositivo(texto: string): number | null {
  const t = texto.trim();
  if (!/^\d+$/.test(t)) return null;
  const n = Number(t);
  return Number.isSafeInteger(n) && n > 0 ? n : null;
}

export function interpretarQuantidade(e: EntradaQuantidade): QuantidadeInterpretada {
  const n = inteiroPositivo(e.texto);
  if (n === null) return { ok: false, motivo: 'Informe um número inteiro maior que zero.' };
  if (!e.porEmbalagem) {
    if (n > TETO_POR_TOQUE) return { ok: false, motivo: `Mais de ${TETO_POR_TOQUE} unidades num toque: confira o número.` };
    return { ok: true, quantidade: n, embalagens: null, unidadesPorEmbalagem: null };
  }
  const m = inteiroPositivo(e.unidadesPorEmbalagemTexto);
  if (m === null) return { ok: false, motivo: 'Informe quantas unidades vêm em cada embalagem (inteiro maior que zero).' };
  const total = n * m;
  if (!Number.isSafeInteger(total) || total > TETO_POR_TOQUE) {
    return { ok: false, motivo: `Mais de ${TETO_POR_TOQUE} unidades num toque: confira o número.` };
  }
  return { ok: true, quantidade: total, embalagens: n, unidadesPorEmbalagem: m };
}

/** "3 unidades" / "36 unidades (3 × 12)". */
export function descreverQuantidade(q: Extract<QuantidadeInterpretada, { ok: true }>): string {
  const un = `${q.quantidade} ${q.quantidade === 1 ? 'unidade' : 'unidades'}`;
  return q.embalagens !== null ? `${un} (${q.embalagens} × ${q.unidadesPorEmbalagem})` : un;
}
