import { describe, expect, it } from 'vitest';

import { descontoDoItemDeRecibo, liquidoDaLinhaOsRecibo, reciboPorContaNoFront } from '../linha-os-recibo';

describe('linha da OS de recibo (OrderDetail)', () => {
  it('o gate do front está LIGADO desde o B4b (vira junto com a flag do banco, migration 20261207230000)', () => {
    expect(reciboPorContaNoFront()).toBe(true);
  });
  it('líquido pela régua exata: 2 × 10,124 − 0 = 20,25; 30 − 1 = 29; 3 × 10,0026 − 0,01 = 29,9978 → 30,00', () => {
    expect(liquidoDaLinhaOsRecibo(2, 10.124, 0)).toBe(20.25);
    expect(liquidoDaLinhaOsRecibo(1, 30, 1)).toBe(29);
    expect(liquidoDaLinhaOsRecibo(3, 10.0026, 0.01)).toBe(30);
  });
  it('desconto maior que a linha, quantidade ou preço ausentes → null ("—"), nunca negativo nem 0', () => {
    expect(liquidoDaLinhaOsRecibo(1, 10, 10.01)).toBeNull();
    // Excesso abaixo de meio centavo: a linha arredonda a −0/0 e só a régua exata do desconto recusa (nunca "R$ 0,00").
    expect(liquidoDaLinhaOsRecibo(1, 10, 10.004)).toBeNull();
    expect(liquidoDaLinhaOsRecibo(undefined, 10, 0)).toBeNull();
    expect(liquidoDaLinhaOsRecibo(1, undefined, 0)).toBeNull();
  });
  it('desconto ilegível não vira número', () => {
    expect([1.5, 0, -1, '2', null, undefined, Number.NaN].map((d) => descontoDoItemDeRecibo({ desconto: d }))).toEqual([1.5, 0, undefined, undefined, undefined, undefined, undefined]);
  });
});
