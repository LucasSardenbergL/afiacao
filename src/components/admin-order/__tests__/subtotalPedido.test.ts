import { describe, expect, it } from 'vitest';
import { subtotalDosItens, valorDaLinha } from '../subtotalPedido';

describe('subtotal do pedido no admin', () => {
  it('desconta o desconto em reais da linha (R$ 30 − R$ 1 = R$ 29)', () => {
    expect(valorDaLinha(30, { quantity: 1, desconto: 1 })).toBe(29);
  });
  it('item legado sem desconto soma preço × quantidade', () => {
    expect(subtotalDosItens([{ quantity: 2 }, { quantity: 1 }], [10, 5.5])).toBe(25.5);
  });
  it('soma linhas com e sem desconto', () => {
    expect(subtotalDosItens([{ quantity: 1, desconto: 1 }, { quantity: 2 }], [30, 5])).toBe(39);
  });
  it('desconto maior que a linha zera a linha, sem valor negativo', () => {
    expect(valorDaLinha(1, { quantity: 1, desconto: 5 })).toBe(0);
  });
});
