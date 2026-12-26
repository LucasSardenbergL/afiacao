import { describe, expect, it } from 'vitest';
import { montarEdicaoMeta } from '../meta-manual';

const base = { em: '1', pp: '2', emax: '4', fixar: false };

describe('montarEdicaoMeta', () => {
  it('fixar grava o par igual ao ponto e ao máximo digitados', () => {
    expect(montarEdicaoMeta({ ...base, fixar: true })).toEqual({
      valores: {
        estoque_minimo: 1, ponto_pedido: 2, estoque_maximo: 4,
        meta_manual_ponto_pedido: 2, meta_manual_estoque_maximo: 4,
      },
    });
  });

  it('sem fixar grava NULL nas duas (desfixa)', () => {
    expect(montarEdicaoMeta(base)).toMatchObject({
      valores: { ponto_pedido: 2, meta_manual_ponto_pedido: null, meta_manual_estoque_maximo: null },
    });
  });

  it('ponto zero é meta válida (só compra quando acaba)', () => {
    expect(montarEdicaoMeta({ em: '0', pp: '0', emax: '1', fixar: true })).toMatchObject({
      valores: { meta_manual_ponto_pedido: 0, meta_manual_estoque_maximo: 1 },
    });
  });

  it.each([
    ['ponto vazio', { pp: ' ' }, /Preencha/],
    ['máximo vazio', { emax: '' }, /Preencha/],
    ['negativo', { pp: '-1' }, /Preencha/],
    ['não numérico', { emax: 'abc' }, /Preencha/],
    ['máximo zero', { em: '0', pp: '0', emax: '0' }, /maior que zero/],
    ['máximo abaixo do ponto', { emax: '1' }, /menor que o ponto/],
    ['mínimo acima do ponto', { em: '3' }, /maior que o ponto/],
  ])('recusa %s', (_nome, parte, msg) => {
    const r = montarEdicaoMeta({ ...base, fixar: true, ...parte });
    expect('erro' in r && r.erro).toMatch(msg);
  });
});
