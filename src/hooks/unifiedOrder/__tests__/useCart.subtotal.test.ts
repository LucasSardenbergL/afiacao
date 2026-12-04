// #4426 — o subtotal do carrinho (tela, pedido gravado e 1ª via) soma as linhas JÁ arredondadas em centavos, a régua
// do cabeçalho que a ingestão grava e do cupom. Era Σ(q × v) em double.
import { describe, it, expect } from 'vitest';
import { subtotalDosProdutos } from '../useCart';

describe('subtotalDosProdutos — centavos por linha (#4426)', () => {
  it('0,5 × 2,01 + 3 × 10,075 = 1,01 + 30,23 = 31,24 (o double dava 31,23)', () => {
    expect(subtotalDosProdutos([{ quantity: 0.5, unit_price: 2.01 }, { quantity: 3, unit_price: 10.075 }])).toBe(31.24);
  });

  it('carrinho vazio é 0 (soma vazia), não NaN', () => {
    expect(subtotalDosProdutos([])).toBe(0);
  });

  it('preço não finito ou linha fora do inteiro seguro → NaN, nunca soma parcial', () => {
    expect(subtotalDosProdutos([{ quantity: 1, unit_price: 10 }, { quantity: 1, unit_price: Number.NaN }])).toBeNaN();
    expect(subtotalDosProdutos([{ quantity: 1e3, unit_price: 1e15 }])).toBeNaN();
  });
});
