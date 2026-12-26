/** Edição manual das metas de um SKU na ficha (Reposição → Revisão). */
export interface EdicaoMeta {
  em: string;
  pp: string;
  emax: string;
  fixar: boolean;
}

export interface ValoresMeta {
  estoque_minimo: number;
  ponto_pedido: number;
  estoque_maximo: number;
  meta_manual_ponto_pedido: number | null;
  meta_manual_estoque_maximo: number | null;
}

/** Vazio é AUSENTE, não zero: `Number('')` gravaria uma meta 0 que ninguém digitou. */
function lerNumero(texto: string): number | null {
  const t = texto.trim();
  if (t === '') return null;
  const n = Number(t);
  return Number.isFinite(n) && n >= 0 ? n : null;
}

/**
 * Valida e monta o UPDATE. Espelha o CHECK `sku_parametros_meta_manual_valida`: ponto ≥ 0, máximo > 0,
 * máximo ≥ ponto, e as duas colunas sempre juntas. Desmarcar "fixar" grava NULL nas duas (o cálculo volta).
 */
export function montarEdicaoMeta(edicao: EdicaoMeta): { valores: ValoresMeta } | { erro: string } {
  const em = lerNumero(edicao.em);
  const pp = lerNumero(edicao.pp);
  const emax = lerNumero(edicao.emax);
  if (em === null || pp === null || emax === null) {
    return { erro: 'Preencha estoque mínimo, ponto de pedido e máximo com números a partir de zero.' };
  }
  if (emax <= 0) return { erro: 'O estoque máximo precisa ser maior que zero.' };
  if (emax < pp) return { erro: 'O estoque máximo não pode ser menor que o ponto de pedido.' };
  if (em > pp) return { erro: 'O estoque mínimo não pode ser maior que o ponto de pedido.' };
  return {
    valores: {
      estoque_minimo: em,
      ponto_pedido: pp,
      estoque_maximo: emax,
      meta_manual_ponto_pedido: edicao.fixar ? pp : null,
      meta_manual_estoque_maximo: edicao.fixar ? emax : null,
    },
  };
}
