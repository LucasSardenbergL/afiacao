// Paridade de COMPORTAMENTO com a edge (Deno não importa de src/; o front espelha o rótulo da cor). Cada caso passa
// pelo código REAL da edge: o rótulo, a remontagem do item do IncluirPedido e os dois comparadores corpo × recibo.
import { describe, expect, it } from 'vitest';

import { itensConferemComRecibo, itensPvDoRecibo } from '../../../../../supabase/functions/_shared/recibo-conta';
import { rotuloCorItem as rotuloEdge } from '../../../../../supabase/functions/omie-vendas-sync/o-que-vai-ao-omie';
import { itensOsConferemComRecibo } from '../../../../../supabase/functions/omie-sync/recibo-os';
import { linhasDaOs, linhasDoPv, precoDoServicoNoRecibo, rotuloCorItem, type ItemPvCorpo } from '../linhas';

const CORES: Array<{ tint_cor_id?: string; tint_nome_cor?: string; descricao?: string }> = [
  {},
  { tint_cor_id: 'A1' },
  { tint_cor_id: 'A1', tint_nome_cor: 'AZUL', descricao: 'TINTA PU QT' },
  { tint_cor_id: 'A1', tint_nome_cor: 'AZUL A1 ESCURO', descricao: 'TINTA GL' },
  { tint_cor_id: ' r7 ', tint_nome_cor: ' vermelho ', descricao: 'BASE 405ML' },
  { tint_cor_id: 'X', tint_nome_cor: 'Y', descricao: 'SELADORA 3,6 LT' },
  { tint_cor_id: 'X', tint_nome_cor: 'Y', descricao: 'LIXA 0,9ML' },
  { tint_cor_id: 'X', tint_nome_cor: 'Y', descricao: null as unknown as string },
];

describe('rotuloCorItem (espelho da edge)', () => {
  it.each(CORES.map((c, i) => [i, c] as const))('caso %i: mesmo texto da edge', (_i, c) => {
    expect(rotuloCorItem(c)).toBe(rotuloEdge(c));
  });
});

const ITENS_PV: ItemPvCorpo[][] = [
  [{ omie_codigo_produto: 111, quantidade: 2, valor_unitario: 10.0026, descricao: 'Lixa' }, { omie_codigo_produto: 112, quantidade: 1, valor_unitario: 9.9974, descricao: 'Disco' }],
  [{ omie_codigo_produto: 111, quantidade: 100, valor_unitario: 7.1249 }],
  [{ omie_codigo_produto: 5, quantidade: 1, valor_unitario: 712.49, descricao: 'TINTA PU QT', tint_cor_id: 'R1', tint_nome_cor: 'VERMELHO' }],
  [{ omie_codigo_produto: 5, quantidade: 1, valor_unitario: 7.12, descricao: 'X' }, { omie_codigo_produto: 5, quantidade: 1, valor_unitario: 7.12, descricao: 'X' }],
];

describe('linhasDoPv × edge real', () => {
  it.each(ITENS_PV.map((x, i) => [i, x] as const))('caso %i: o comparador da edge aceita o corpo e remonta o MESMO item', (_i, itens) => {
    const linhas = linhasDoPv(itens);
    expect(itensConferemComRecibo(itens, linhas, rotuloEdge)).toBe(true);
    // A cor congelada é a que o payload leva (itensPvDoRecibo lança se não for) e o item volta igual.
    const remontado = itensPvDoRecibo(linhas, rotuloEdge);
    expect(remontado.map((i) => [i.omie_codigo_produto, i.quantidade, i.valor_unitario, i.tint_cor_id ?? null]))
      .toEqual(itens.map((i) => [i.omie_codigo_produto, i.quantidade, i.valor_unitario, i.tint_cor_id ?? null]));
  });

  it('vermelho × azul ao mesmo preço: a cor entra na linha e a edge recusa o par trocado', () => {
    const vermelho = [{ omie_codigo_produto: 5, quantidade: 1, valor_unitario: 712.49, descricao: 'T QT', tint_cor_id: 'R1', tint_nome_cor: 'VERMELHO' }];
    const azul = [{ ...vermelho[0], tint_cor_id: 'A1', tint_nome_cor: 'AZUL' }];
    expect(itensConferemComRecibo(azul, linhasDoPv(vermelho), rotuloEdge)).toBe(false);
  });
});

describe('linhasDaOs × edge real', () => {
  it('a orçar vai null e casa; o 0 do legado NÃO casa com a linha a orçar (por isso o null antes do 0)', () => {
    const itens = [
      { category: 'Afiação 7', quantity: 2, omie_codigo_servico: 7, unitPrice: 10.121 },
      { category: 'Avulso', quantity: 1, unitPrice: precoDoServicoNoRecibo(0) },
    ];
    const linhas = linhasDaOs(itens);
    expect(linhas.map((l) => [l.codigo, l.descricao, l.unitario])).toEqual([['7', null, 10.121], [null, 'Avulso', null]]);
    expect(itensOsConferemComRecibo(itens, linhas)).toBe(true);
    expect(itensOsConferemComRecibo([itens[0], { ...itens[1], unitPrice: 0 }], linhas)).toBe(false);
  });

  it('precoDoServicoNoRecibo: só > 0 é preço', () => {
    expect([25, 0, -1, null, undefined, Number.NaN].map(precoDoServicoNoRecibo)).toEqual([25, null, null, null, null, null]);
  });
});
